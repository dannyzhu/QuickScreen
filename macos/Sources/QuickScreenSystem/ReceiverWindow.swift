import AppKit
import AVFoundation
import CoreMedia
import ImageIO
import Observation

/// The display surface lives independently of the sender, tools and controls.
@MainActor @Observable
public final class ReceiverWindow: NSObject, NSWindowDelegate {
    public private(set) var window: NSWindow?
    public var debugText = "" {
        didSet {
            let hud = videoView?.hud ?? (window?.contentView as? WaitingView)?.hud
            hud?.update(debugText)
        }
    }
    public var onPrivacyStop: (() -> Void)?
    public var onStop: (() -> Void)?
    @ObservationIgnored fileprivate weak var mediaController: ReceiverPlayer?
    public var onControls: (() -> Void)?
    var onToggleDebug: (() -> Void)?
    public var onScreenUnavailable: (() -> Void)?
    var onDisplayChange: ((_ enteredFullscreen: Bool) -> Void)?
    var followsWindow = false
    public var presentation: MacReceiver.DisplayMode { mode }
    public private(set) var screenUnavailable = false
    public var screenID: UInt32? {
        didSet {
            guard oldValue != screenID || (screenUnavailable && target != nil) else { return }
            rememberedFrame = nil
            miniFrame = nil
            screenUnavailable = false
            placeOnTarget()
            updateStyle()
        }
    }
    public var alwaysOnTop = false { didSet { updateStyle() } }
    public var aspect = "fit" { didSet { videoView?.setAspect(aspect) } }
    typealias DisplayMode = MacReceiver.DisplayMode
    private var mode: DisplayMode = .window
    public var pictureInPicture: Bool {
        get { mode == .pip }
        set { if newValue != pictureInPicture { select(newValue ? .pip : .window) } }
    }

    func select(_ requested: DisplayMode) {
        guard mode != requested else { return reconcileFullscreen() }
        mode = requested
        // Restore the standard style before asking AppKit to create a Space.
        // On the way back, wait for didExit before changing the title bar.
        updateStyle()
        reconcileFullscreen()
    }

    private var miniFrame: NSRect?
    private var normalFrame: NSRect?
    private var rememberedFrame: NSRect?
    private var videoView: VideoView? { window?.contentView as? VideoView }
    private enum SpaceTransition {
        case requested(UUID)
        case animating
    }
    private var transition: SpaceTransition?
    private var canRetryExit = false
    private var transitioning: Bool { transition != nil }
    private var wantsFullscreen: Bool { mode == .fullscreen }
    private let present: Bool
    @ObservationIgnored private var sleepActivity: NSObjectProtocol?
    var preventingSleep: Bool { sleepActivity != nil }

    static func sleepOptions(visible: Bool, fullscreen: Bool, keepScreenOn: Bool) -> ProcessInfo.ActivityOptions {
        guard visible && (fullscreen || keepScreenOn) else { return [] }
        return [.idleDisplaySleepDisabled, .idleSystemSleepDisabled]
    }

    private func updateDisplaySleep() {
        // A visible presentation on a second monitor need not be the key window.
        let options = Self.sleepOptions(
            visible: present && window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden,
            fullscreen: window?.styleMask.contains(.fullScreen) == true,
            keepScreenOn: standbyStyle.keepScreenOn)
        if !options.isEmpty && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(options: options,
                reason: "QuickScreen 正在展示接收画面")
        } else if options.isEmpty, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    @objc private func visibilityChanged(_ notification: Notification) { updateDisplaySleep() }

    public func windowDidMiniaturize(_ notification: Notification) { updateDisplaySleep() }
    public func windowDidDeminiaturize(_ notification: Notification) { updateDisplaySleep() }

    isolated deinit {
        if let activity = sleepActivity { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// Pass false to lay out the same surface offscreen without activating a desktop.
    public init(present: Bool = true) {
        self.present = present
        super.init()
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    private var target: NSScreen? {
        guard let screenID else { return NSScreen.main }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screenID
        }
    }

    @objc private func screensChanged() {
        // AppKit may move an orphaned window to the main screen. Blank immediately,
        // then let the session settle the new topology before selecting any output.
        if screenID != nil && target == nil { protectScreen() }
        (window?.contentView as? WaitingView)?.needsLayout = true
        onDisplayChange?(false)
    }

    private func placeOnTarget() {
        guard let target else { return protectScreen() }
        guard let window else { return }
        (window.contentView as? WaitingView)?.needsLayout = true
        if screenID != nil && target !== window.screen && !followsWindow {
            if transitioning || window.styleMask.contains(.fullScreen) {
                // A native Space cannot be moved by changing its frame. Rehost
                // the live view, retaining the playback layer and its timebase.
                let content = window.contentView
                (window as? PlaybackWindow)?.trackFullscreenCursor(false)
                window.delegate = nil
                window.orderOut(nil)
                window.contentView = nil
                window.close()
                self.window = nil
                normalFrame = nil
                transition = nil
                if let replacement = surface() {
                    replacement.contentView = content
                    reveal(replacement, wantsFullscreen)
                }
                return
            }
            center(window, in: target)
            if let frame = normalFrame {
                let bounds = target.visibleFrame
                normalFrame = NSRect(x: bounds.midX - frame.width / 2, y: bounds.midY - frame.height / 2,
                                     width: frame.width, height: frame.height)
            }
        } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            center(window, in: target)
        }
    }

    private func protectScreen() {
        hide()
        if !screenUnavailable {
            screenUnavailable = true
            onScreenUnavailable?()
        }
    }

    private func center(_ window: NSWindow, in target: NSScreen) {
        let bounds = target.visibleFrame
        let size = NSSize(width: min(bounds.width, window.frame.width), height: min(bounds.height, window.frame.height))
        window.setFrame(NSRect(x: bounds.midX - size.width/2, y: bounds.midY - size.height/2,
                               width: size.width, height: size.height), display: false)
    }

    private func surface() -> NSWindow? {
        guard !screenUnavailable else { return nil }
        if screenID != nil && target == nil { protectScreen(); return nil }
        if let window { return window }
        _ = NSApplication.shared
        let w = PlaybackWindow(contentRect: .init(x: 0, y: 0, width: 960, height: 540),
                         styleMask: PlaybackWindow.standardStyle,
                         backing: .buffered, defer: false)
        w.title = "QuickScreen"
        w.contentMinSize = NSSize(width: 384, height: 216)
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.delegate = self
        w.observeMenuTracking()
        if let target {
            if let previous = rememberedFrame, target.visibleFrame.contains(previous) {
                w.setFrame(previous, display: false)
            } else { center(w, in: target) }
        }
        window = w
        updateStyle()
        return w
    }

    // Retain only one decoded background across a cast, never the standby
    // controls, PIN, animation timer or a frame from the video surface.
    @ObservationIgnored private var savedPoster: WaitingView.Poster?
    var showingStandby: Bool { window?.contentView is WaitingView }
    public var currentWallpaper: URL? { (window?.contentView as? WaitingView)?.current }
    public func advanceWallpaper() { (window?.contentView as? WaitingView)?.advance() }
    public var wallpaperInterval: TimeInterval = 15 { didSet { refreshWallpaper() } }
    public var wallpaper4K = true { didSet { refreshWallpaper() } }
    public var wallpaperHDR = true { didSet { refreshWallpaper() } }
    public var wallpaperMotion = "both" { didSet { refreshWallpaper() } }
    public var standbyStyle = MacReceiver.Settings() {
        didSet {
            updateDisplaySleep()
            if oldValue.loadingScalePct != standbyStyle.loadingScalePct {
                videoView?.loadingScalePct = standbyStyle.loadingScalePct
            }
            if oldValue.debug != standbyStyle.debug {
                window?.contentView?.menu?.items.first { $0.action == #selector(toggleDebug) }?.state =
                    standbyStyle.debug ? .on : .off
            }
            standbyTemplate = standbyStyle.template
            standbyClock = standbyStyle.standbyClock
            standbyDate = standbyStyle.standbyDate
            standbyGuide = standbyStyle.standbyGuide
            wallpaperMotion = standbyStyle.wallpaperMotion
            wallpaperInterval = TimeInterval(standbyStyle.wallpaperInterval)
            wallpaper4K = standbyStyle.wallpaper4K
            wallpaperHDR = standbyStyle.wallpaperHDR
            refreshStandby()
        }
    }
    public var standbyManagementURL: URL? { didSet { refreshStandby() } }
    public var standbyWallpaperURLs: [URL] = [] {
        didSet { (window?.contentView as? WaitingView)?.setOrderedWallpapers(standbyWallpaperURLs) }
    }
    public var standbyTemplate = MacReceiver.Settings().template { didSet { refreshStandby() } }
    public var standbyAirPlay = false { didSet { refreshStandby() } }
    public var standbyClock = true { didSet { refreshStandby() } }
    public var standbyDate = true { didSet { refreshStandby() } }
    public var standbyGuide = true { didSet { refreshStandby() } }
    public var standbyLogo: URL? { didSet { refreshStandby() } }
    /// Only the receiver's rotating session PIN may be passed in, never a persisted secret.
    public var standbyPIN: String? { didSet { refreshStandby() } }

    private func refreshStandby() {
        guard let page = window?.contentView as? WaitingView else { return }
        var style = standbyStyle
        style.template = standbyTemplate
        style.standbyClock = standbyClock
        style.standbyDate = standbyDate
        style.standbyGuide = standbyGuide
        page.canvas.style = style
        page.canvas.airPlay = standbyAirPlay
        page.canvas.management = standbyManagementURL
        page.setLogo(style.logoVisible ? standbyLogo : nil)
        page.setPIN(standbyPIN)
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        if screenID != nil && target == nil { protectScreen(); return }
        onDisplayChange?(false)
        refreshWallpaper()
        (window?.contentView as? WaitingView)?.needsLayout = true
    }

    private func refreshWallpaper() {
        guard let page = window?.contentView as? WaitingView else { return }
        let headroom = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        page.setQuality(maxPixels: wallpaper4K ? 3840 : 1920, hdr: wallpaperHDR && headroom > 1)
        page.motion = wallpaperMotion
        page.setInterval(wallpaperInterval)
    }

    public func standby(name: String, code: String, host: String, fullscreen: Bool, wallpaper: URL?) {
        guard let w = surface() else { return }
        debugText = ""
        detachMenu()
        videoView?.clear()
        let source = wallpaper?.isFileURL == true ? wallpaper : nil
        let view: WaitingView
        if let current = w.contentView as? WaitingView, current.source == source {
            view = current
        } else {
            (w.contentView as? WaitingView)?.setPIN(nil)
            view = WaitingView(frame: w.contentLayoutRect)
            w.contentView = view
        }
        view.updateIdentity(name: name, code: code, host: host)
        refreshStandby()
        refreshWallpaper()
        view.start(source, ordered: standbyWallpaperURLs, restoring: savedPoster)
        savedPoster = nil
        reveal(w, fullscreen)
    }

    func showMedia(_ controller: ReceiverPlayer, fullscreen: Bool) {
        show(player: controller.player, fullscreen: fullscreen, continuousVideo: controller.isFCUP,
             controller: controller)
    }

    public func show(player: AVPlayer?, fullscreen: Bool, continuousVideo: Bool = false) {
        show(player: player, fullscreen: fullscreen, continuousVideo: continuousVideo, controller: nil)
    }

    private func show(player: AVPlayer?, fullscreen: Bool, continuousVideo: Bool, controller: ReceiverPlayer?) {
        guard let w = surface() else { return }
        detachMenu()
        videoView?.clear()
        if let standby = w.contentView as? WaitingView {
            savedPoster = standby.snapshot
            standby.setPIN(nil)
        }
        mediaController = controller
        let view = VideoView(frame: w.contentLayoutRect, player: player,
                             loadingScalePct: standbyStyle.loadingScalePct)
        view.setAspect(aspect)
        view.mediaMetrics = controller?.mediaMetrics
        if let controller {
            view.bindCaptions(controller)
            view.setPaused(controller.pausedByUser)
            controller.onPauseIndicator = { [weak view] in view?.setPaused($0) }
        }
        view.hud.update(debugText)
        w.contentView = view
        if continuousVideo, let item = player?.currentItem { view.follow(item) }
        reveal(w, fullscreen)
    }

    func setNativeCaptions(_ enabled: Bool) { videoView?.nativeCaptions = enabled }

    /// Dimensions of the last frame submitted to the native video layer.
    public var pictureSize: NSSize? { videoView?.pictureSize }
    @discardableResult public func display(_ buffer: CVPixelBuffer) -> Bool { videoView?.submit(buffer) == true }

    private func updateStyle() {
        guard let w = window, !transitioning, !w.styleMask.contains(.fullScreen) else { return }
        w.level = alwaysOnTop ? .floating : .normal
        if pictureInPicture {
            w.collectionBehavior = screenID == nil || followsWindow ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
            guard normalFrame == nil else { return }
            normalFrame = w.frame
            w.styleMask = [.resizable]
            w.isMovableByWindowBackground = true
            w.contentAspectRatio = pictureSize ?? NSSize(width: 16, height: 9)
            if let miniFrame, w.screen?.visibleFrame.contains(miniFrame) == true {
                w.setFrame(miniFrame, display: true)
                return
            }
            w.setContentSize(NSSize(width: 400, height: 225))
            if let frame = w.screen?.visibleFrame {
                w.setFrameOrigin(NSPoint(x: frame.maxX - w.frame.width - 18, y: frame.minY + 18))
            }
        } else {
            if let normalFrame {
                miniFrame = w.frame
                w.isMovableByWindowBackground = false
                w.styleMask = PlaybackWindow.standardStyle
                w.contentResizeIncrements = NSSize(width: 1, height: 1)
                w.setFrame(normalFrame, display: true)
                self.normalFrame = nil
            }
            w.collectionBehavior = [.fullScreenPrimary]
        }
    }

    private func detachMenu() {
        videoView?.cancelClick()
        mediaController?.onPauseIndicator = nil
        mediaController = nil
        guard let menu = window?.contentView?.menu else { return }
        menu.cancelTracking()
        (window?.contentView as? ReceiverSurfaceView)?.prepareMenu = nil
        menu.removeAllItems()
        window?.contentView?.menu = nil
    }

    fileprivate func toggleVideo() {
        guard let player = mediaController, player.isActive else { return }
        if player.pausedByUser { player.resume() } else { player.pause() }
    }

    private func configureMenu() {
        guard let view = window?.contentView as? ReceiverSurfaceView else { return }
        let menu = NSMenu()
        view.menu = menu
        view.prepareMenu = { [weak self] menu in self?.populate(menu) }
        populate(menu)
    }

    // Tracks arrive asynchronously and the sender can change playback at any time.
    private func populate(_ menu: NSMenu) {
        guard menu === window?.contentView?.menu else { return }
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, key: String = "", check: Bool = false) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.state = check ? .on : .off
        }
        if let mediaController {
            ReceiverPlaybackMenu.append(to: menu, player: mediaController)
            menu.addItem(.separator())
        } else {
            add("播放控制", #selector(controls), key: "k")
        }
        add("画中画", #selector(showMini), check: mode == .pip)
        add("窗口", #selector(showWindow), check: mode == .window)
        add("全屏", #selector(showFullScreen), check: mode == .fullscreen)
        menu.addItem(.separator())
        add("始终置顶", #selector(toggleTop), check: alwaysOnTop)
        if onToggleDebug != nil {
            add("显示调试信息", #selector(toggleDebug), check: standbyStyle.debug)
        }
        menu.addItem(.separator())
        add("结束接收", #selector(endSession))
        add("停止接收服务", #selector(privacyStop))
    }

    @objc fileprivate func controls() {
        guard mediaController != nil else { onControls?(); return }
        guard let view = window?.contentView else { return }
        guard let menu = view.menu else { return }
        populate(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX, y: view.bounds.midY), in: view)
    }
    @objc private func showMini() { select(.pip) }
    @objc private func showWindow() { select(.window) }
    @objc private func showFullScreen() { select(.fullscreen) }
    @objc private func toggleTop() { alwaysOnTop.toggle(); configureMenu() }
    @objc private func toggleDebug() { onToggleDebug?() }
    @objc private func privacyStop() { onPrivacyStop?() }
    @objc private func endSession() { window?.performClose(nil) }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The session can synchronously replace video with standby in this
        // same Space. Closing first would discard the last decoded poster.
        let closing = sender.contentView
        onStop?()
        if window === sender, sender.contentView === closing { hide() }
        return false
    }

    private func reveal(_ w: NSWindow, _ fullscreen: Bool) {
        if !pictureInPicture {
            mode = fullscreen ? .fullscreen : .window
        }
        configureMenu()
        guard present else { return }
        if !w.isVisible && !transitioning { w.orderFront(nil) }
        updateDisplaySleep()
        reconcileFullscreen()
    }

    private func reconcileFullscreen(retry: Bool = true) {
        guard let window, present, !transitioning,
              window.styleMask.contains(.fullScreen) != wantsFullscreen else { return }
        let request = UUID()
        transition = .requested(request)
        canRetryExit = retry && !wantsFullscreen
        window.toggleFullScreen(nil)

        // An ignored toggle sends neither willEnter/willExit nor a failure.
        guard case .requested(request) = transition else { return }
        checkTransition(window, request: request, retry: retry)
    }

    private func checkTransition(_ window: NSWindow, request: UUID, retry: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak window] in
            guard let self, let window, self.window === window,
                  case .requested(request) = self.transition else { return }
            self.transition = nil
            self.updateDisplaySleep()
            self.updateStyle()
            if retry { self.reconcileFullscreen(retry: false) }
        }
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        if !transitioning { mode = .fullscreen }
        transition = .animating
    }
    public func windowWillExitFullScreen(_ notification: Notification) {
        (notification.object as? PlaybackWindow)?.trackFullscreenCursor(false)
        if !transitioning {
            mode = .window
            canRetryExit = false
        }
        transition = .animating
    }
    public func windowDidEnterFullScreen(_ notification: Notification) {
        transition = nil
        (notification.object as? PlaybackWindow)?.trackFullscreenCursor(true)
        updateDisplaySleep()
        onDisplayChange?(true)
        reconcileAfterTransition()
    }
    public func windowDidExitFullScreen(_ notification: Notification) {
        (notification.object as? PlaybackWindow)?.trackFullscreenCursor(false)
        transition = nil
        updateDisplaySleep()
        updateStyle()
        reconcileAfterTransition()
    }

    // AppKit ignores another toggle while delivering didEnter/didExit.
    private func reconcileAfterTransition() {
        guard let window, window.styleMask.contains(.fullScreen) != wantsFullscreen else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            self.reconcileFullscreen()
        }
    }

    public func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transition = nil
        if wantsFullscreen { mode = .window }
        updateDisplaySleep()
        updateStyle()
    }
    public func windowDidFailToExitFullScreen(_ window: NSWindow) {
        guard window === self.window else { return }
        (window as? PlaybackWindow)?.trackFullscreenCursor(window.styleMask.contains(.fullScreen))
        // Exiting from another Space can report failure immediately before didExit.
        // Keep the requested mode. didExit cancels this check by clearing the token.
        let request = UUID()
        transition = .requested(request)
        checkTransition(window, request: request, retry: canRetryExit)
    }

    public func hide() {
        hideForSourceChange()
        mode = standbyStyle.preferredDisplayMode
    }

    // The sender can retire its picture, but only a local close resets the display mode.
    func hideForSourceChange() {
        (window as? PlaybackWindow)?.trackFullscreenCursor(false)
        savedPoster = nil
        if let window, !window.styleMask.contains(.fullScreen), !transitioning {
            rememberedFrame = normalFrame ?? window.frame
        }
        normalFrame = nil
        miniFrame = nil
        transition = nil
        detachMenu()
        videoView?.clear()
        (window?.contentView as? WaitingView)?.setPIN(nil)
        window?.delegate = nil
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        window = nil
        updateDisplaySleep()
        debugText = ""
    }
}

@MainActor
private class ReceiverSurfaceView: NSView {
    // The HUD, logo and status labels are decorative. Double-clicks there
    // should behave exactly like clicks on the underlying picture.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    // Delay PiP dragging until movement so the second click can toggle fullscreen.
    private var dragStart: NSEvent?
    private var clickStart: NSPoint?
    private var pendingClick: Task<Void, Never>?
    func cancelClick() {
        pendingClick?.cancel()
        pendingClick = nil
        clickStart = nil
        dragStart = nil
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        cancelClick()
        guard let owner = window?.delegate as? ReceiverWindow else { return }
        if event.clickCount.isMultiple(of: 2) && event.clickCount > 0 {
            owner.select(owner.presentation == .fullscreen ? .window : .fullscreen)
        } else {
            if owner.pictureInPicture { dragStart = event }
            if owner.mediaController?.isActive == true { clickStart = event.locationInWindow }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let p = clickStart, hypot(event.locationInWindow.x - p.x, event.locationInWindow.y - p.y) < 4 { return }
        clickStart = nil
        guard let start = dragStart else { return }
        dragStart = nil
        window?.performDrag(with: start)
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil; clickStart = nil }
        guard clickStart != nil, bounds.contains(convert(event.locationInWindow, from: nil)),
              let owner = window?.delegate as? ReceiverWindow,
              let item = owner.mediaController?.player.currentItem else { return }
        pendingClick = Task { @MainActor [weak self, weak owner, weak item] in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            guard let self, let owner, let item, owner.window?.contentView === self,
                  owner.mediaController?.player.currentItem === item else { return }
            owner.toggleVideo()
        }
    }

    var prepareMenu: ((NSMenu) -> Void)?
    override func menu(for event: NSEvent) -> NSMenu? {
        cancelClick()
        guard let menu else { return nil }
        prepareMenu?(menu)
        return menu
    }
}

@MainActor
private final class WaitingView: ReceiverSurfaceView {
    let hud = ReceiverHUD()
    lazy var canvas = StandbyCanvas(self)
    private var logoURL: URL?
    private var logoLoad: Task<Void, Never>?
    private var linkTask: Task<Void, Never>?
    private var minute = -1
    private var timer: Timer?
    private var interval: TimeInterval = 30
    private var nextChange = Date.distantFuture
    private(set) var source: URL?
    struct Poster {
        let wallpaper: Wallpaper
        let source: URL?
        let ordered: [URL]
        let maxPixels: Int
        let hdr: Bool
    }
    private var decoded: Wallpaper?
    var current: URL? { decoded?.url }
    var snapshot: Poster? {
        decoded.map { Poster(wallpaper: $0, source: source, ordered: ordered, maxPixels: maxPixels, hdr: hdr) }
    }
    private var ordered: [URL] = []
    private var load: Task<Void, Never>?
    private var wallpaperLayer: CALayer?
    private var maxPixels = 3840
    private var hdr = false
    var motion = "both" {
        didSet {
            guard oldValue != motion, let wallpaperLayer else { return }
            animate(wallpaperLayer)
        }
    }
    private var landscape = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        _ = canvas
        addSubview(hud)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateClock() }
        }
    }

    func updateIdentity(name: String, code: String, host: String) {
        canvas.name = name
        canvas.code = code
        if canvas.host != host {
            canvas.host = host
            canvas.networkLink = .lan
            refreshLink()
        }
    }

    private func refreshLink() {
        linkTask?.cancel()
        let endpoint = canvas.host
        guard !endpoint.isEmpty else { return }
        let ip = endpoint.lastIndex(of: ":").map { String(endpoint[..<$0]) } ?? endpoint
        linkTask = Task { [weak self] in
            let link = await Task.detached(priority: .utility) { ReceiverSystemMetrics.standbyLink(host: ip) }.value
            guard !Task.isCancelled, let self, self.canvas.host == endpoint, self.canvas.networkLink != link else { return }
            self.canvas.networkLink = link
            self.needsLayout = true
        }
    }

    func setPIN(_ value: String?) {
        if let value, value.utf8.count == 4, value.utf8.allSatisfy({ (48...57).contains($0) }) {
            canvas.pin = value
        } else {
            canvas.pin = ""
        }
        refreshCanvas()
    }

    func setLogo(_ url: URL?) {
        guard url != logoURL else { return }
        logoLoad?.cancel()
        logoURL = url
        canvas.logo.image = nil
        guard let url, url.isFileURL, !url.hasDirectoryPath else { return }
        logoLoad = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                Wallpaper.read(url, maxPixels: 768)
            }
            let image = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let image, let self, self.logoURL == url else { return }
            self.canvas.logo.image = NSImage(cgImage: image, size: .zero)
            self.refreshCanvas()
        }
    }

    private func updateClock() {
        let now = Date()
        let phase = Int(now.timeIntervalSince1970 / 60)
        if phase != minute {
            if minute >= 0 { refreshLink() }
            minute = phase
            refreshCanvas()
        }
        if interval > 0 && now >= nextChange { advance() }
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { timer?.invalidate(); load?.cancel(); logoLoad?.cancel(); linkTask?.cancel() }

    func setInterval(_ value: TimeInterval) {
        let value = value <= 0 ? 0 : max(5, min(value, 3600))
        guard interval != value else { return }
        interval = value
        if source != nil || !ordered.isEmpty { nextChange = Date().addingTimeInterval(interval) }
    }

    func start(_ url: URL?, ordered: [URL], restoring poster: Poster?) {
        if let poster, poster.source == url, poster.ordered == ordered,
           poster.maxPixels == maxPixels, poster.hdr == hdr,
           poster.wallpaper.isCurrent {
            source = url
            self.ordered = ordered
            decoded = poster.wallpaper
            canvas.lightPoster = poster.wallpaper.lightPanel
            transition(to: poster.wallpaper.image)
            nextChange = Date().addingTimeInterval(interval)
            return
        }
        let initial = source == nil && self.ordered.isEmpty
        source = url
        setOrderedWallpapers(ordered)
        if initial && self.ordered.isEmpty { advance() }
    }

    func setOrderedWallpapers(_ urls: [URL]) {
        let local = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        guard ordered != local else { return }
        load?.cancel()
        load = nil
        ordered = local
        decoded = nil
        wallpaperLayer = nil
        canvas.poster.sublayers?.forEach { $0.removeFromSuperlayer() }
        refreshCanvas()
        advance()
    }

    func setQuality(maxPixels: Int, hdr: Bool) {
        guard self.maxPixels != maxPixels || self.hdr != hdr else { return }
        self.maxPixels = maxPixels
        self.hdr = hdr
        load?.cancel()
        load = nil
        advance(reload: true)
    }

    func advance(reload: Bool = false) {
        guard let source = ordered.first ?? source, load == nil else { return }
        let urls = reload && current != nil ? [] : ordered
        let previous = current
        let selection = reload ? previous ?? source : source
        let (limit, extended) = (maxPixels, hdr)
        load = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                Wallpaper.next(source: selection, ordered: urls, after: reload ? nil : previous, maxPixels: limit, hdr: extended)
            }
            let next = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.load = nil
            self.nextChange = Date().addingTimeInterval(self.interval)
            guard let next else { self.refreshCanvas(); return }
            self.decoded = next
            self.canvas.lightPoster = next.lightPanel
            if next.url == previous, let old = self.wallpaperLayer {
                self.setImage(next.image, on: old)
                self.refreshCanvas()
                return
            }
            self.transition(to: next.image)
        }
        if wallpaperLayer == nil { refreshCanvas() }
    }

    private func setImage(_ image: CGImage, on background: CALayer) {
        var extended = image.bitsPerComponent > 8
        if #available(macOS 15, *) { extended = image.contentHeadroom > 1 }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if #available(macOS 26, *) {
            background.preferredDynamicRange = hdr && extended ? .high : .standard
        } else {
            background.wantsExtendedDynamicRangeContent = hdr && extended
        }
        background.contents = image
        CATransaction.commit()
    }

    private func transition(to image: CGImage) {
        let background = CALayer()
        setImage(image, on: background)
        background.contentsGravity = .resizeAspectFill
        background.frame = canvas.poster.bounds
        canvas.poster.addSublayer(background)
        landscape = image.width >= image.height
        animate(background)
        // Keep the outgoing animation running until completely covered by the next image.
        let old = wallpaperLayer
        wallpaperLayer = background
        refreshCanvas()
        guard let old else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 1.2
        CATransaction.begin()
        CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
        background.add(fade, forKey: "crossfade")
        CATransaction.commit()
    }

    private func animate(_ image: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for key in ["transform.scale", "transform.translation.x", "transform.translation.y"] {
            image.removeAnimation(forKey: key)
        }
        image.transform = CATransform3DIdentity
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        func add(_ key: String, from: CGFloat, to: CGFloat) {
            let effect = CABasicAnimation(keyPath: key)
            effect.fromValue = from
            effect.toValue = to
            effect.duration = 18
            effect.autoreverses = true
            effect.repeatCount = .infinity
            effect.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            image.add(effect, forKey: key)
        }
        if motion == "breathe" || motion == "both" {
            add("transform.scale", from: 1.08, to: 1.20)
        }
        if motion == "pan" || motion == "both" {
            if motion == "pan" { image.transform = CATransform3DMakeScale(1.08, 1.08, 1) }
            let span = min(bounds.width, bounds.height) * 0.03
            add(landscape ? "transform.translation.x" : "transform.translation.y", from: -span, to: span)
        }
    }

    override func layout() {
        super.layout()
        refreshCanvas()
        hud.place(in: bounds)
    }

    private func refreshCanvas() {
        canvas.hasPoster = wallpaperLayer != nil || load != nil
        canvas.redraw()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in canvas.poster.sublayers ?? [] {
            layer.contentsGravity = canvas.style.fitMode == "contain" ? .resizeAspect : .resizeAspectFill
            layer.bounds = canvas.poster.bounds
            layer.position = CGPoint(x: canvas.poster.bounds.midX, y: canvas.poster.bounds.midY)
        }
        CATransaction.commit()
    }
}

@MainActor
private final class VideoView: ReceiverSurfaceView {
    private let resumeButton = CALayer()
    private let playSymbol = CAShapeLayer()

    func setPaused(_ paused: Bool) {
        if resumeButton.superlayer == nil {
            resumeButton.name = "ResumePlayback"
            resumeButton.zPosition = 5
            resumeButton.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
            resumeButton.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
            resumeButton.borderWidth = 1
            playSymbol.fillColor = NSColor.white.cgColor
            resumeButton.addSublayer(playSymbol)
            layer?.addSublayer(resumeButton)
            needsLayout = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resumeButton.isHidden = !paused
        CATransaction.commit()
    }

    let hud = ReceiverHUD()
    private let playerLayer = AVPlayerLayer()
    private var captions: ReceiverCaptions?

    func bindCaptions(_ player: ReceiverPlayer) {
        let overlay = ReceiverCaptions(player: player)
        captions = overlay
        layer?.addSublayer(overlay.text)
        player.captionOverlay = overlay
        overlay.attach(player.player.currentItem)
        overlay.resize(bounds: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }
    weak var mediaMetrics: ReceiverMediaMetrics?
    private var frames: AVPlayerItemVideoOutput?
    private weak var followedItem: AVPlayerItem?
    private var refresh: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    var nativeCaptions = false {
        didSet {
            if nativeCaptions, frames != nil { direct.isHidden = true }
        }
    }

    // A weak target avoids keeping the playback surface alive via the run loop.
    @MainActor private final class Tick: NSObject {
        weak var surface: VideoView?
        @objc func next(_ link: CADisplayLink) {
            guard let surface else { link.invalidate(); return }
            surface.render(at: link.targetTimestamp)
        }
    }

    // The player still owns timing, audio, ABR and captions. Reuse one native
    // sample layer through format changes, without flushing on a missing frame.
    func follow(_ item: AVPlayerItem) {
        guard let screen = window?.screen ?? NSScreen.main else { return }
        attachFrames(item)
        direct.isHidden = true
        layer?.insertSublayer(direct, above: playerLayer)
        let tick = Tick()
        tick.surface = self
        let link = screen.displayLink(target: tick, selector: #selector(Tick.next(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        refresh = link
        link.add(to: .main, forMode: .common)
    }

    // FCUP can replace a failed item in the same session. Keep the display
    // link, window, and last submitted picture until a new pixel arrives.
    private func attachFrames(_ item: AVPlayerItem) {
        if let frames { followedItem?.remove(frames) }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        followedItem = item
        frames = output
        lastFrameTime = nil
    }

    private func render(at hostTime: CFTimeInterval) {
        guard let player = playerLayer.player, let item = player.currentItem else {
            detachFrames()
            return
        }
        if followedItem !== item { attachFrames(item) }
        guard let output = frames else { return }
        var actual = CMTime.invalid
        let time = output.itemTime(forHostTime: hostTime)
        guard time.isNumeric, output.hasNewPixelBuffer(forItemTime: time),
              let pixel = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &actual) else {
            // If an output stops supplying frames, allow normal AVPlayer
            // rendering again. Pauses retain the same picture indefinitely.
            if let lastFrameTime, hostTime - lastFrameTime > 1.5,
               player.timeControlStatus == .playing, playerLayer.isReadyForDisplay {
                direct.isHidden = true
            }
            return
        }
        mediaMetrics?.startup.firstPixel()
        guard submit(pixel) else { return }
        if !nativeCaptions { mediaMetrics?.startup.firstSubmission(target: hostTime) }
        if !hud.isHidden { mediaMetrics?.presented(target: time.seconds, actual: actual.seconds) }
        lastFrameTime = hostTime
        // AVPlayer composites the user's subtitle styling on its own layer.
        direct.isHidden = nativeCaptions
        if !nativeCaptions { finishLoading() }
    }

    private func detachFrames() {
        refresh?.invalidate()
        refresh = nil
        if let output = frames {
            followedItem?.remove(output)
            direct.isHidden = true
            direct.sampleBufferRenderer.flush(removingDisplayedImage: true)
            pictureSize = nil
        }
        followedItem = nil
        frames = nil
        lastFrameTime = nil
    }
    private let loading = NSTextField(labelWithString: "正在加载视频…")
    private let background = CAGradientLayer()
    private let cover = CALayer()
    private let icon = CAShapeLayer()
    private let triangle = CAShapeLayer()
    private let pill = CALayer()
    private let spinner = CALayer()
    var loadingScalePct: Int { didSet { needsLayout = true } }
    private var artworkTask: Task<Void, Never>?
    private var readyObservation: NSKeyValueObservation?
    private let direct = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private(set) var pictureSize: NSSize?

    init(frame: NSRect, player: AVPlayer?, loadingScalePct: Int) {
        self.loadingScalePct = loadingScalePct
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.player = player
        layer?.addSublayer(player == nil ? direct : playerLayer)
        showLoading(item: player?.currentItem)
        if player != nil {
            readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.playerLayer.isReadyForDisplay else { return }
                    if self.frames == nil || self.nativeCaptions {
                        self.mediaMetrics?.startup.firstSubmission(target: CACurrentMediaTime())
                    }
                    self.finishLoading()
                    self.readyObservation = nil
                }
            }
        }
        addSubview(hud)
    }

    required init?(coder: NSCoder) { nil }

    private func showLoading(item: AVPlayerItem?) {
        background.name = "VideoStartupBackground"
        background.zPosition = 1
        background.masksToBounds = true
        background.type = .radial
        background.colors = [0xf3f4f6, 0xe6e8ec, 0xd4d6db].map { NSColor(rgb: $0).cgColor }
        background.locations = [0, 0.55, 1]
        background.startPoint = CGPoint(x: 0.5, y: 0.57)
        background.endPoint = CGPoint(x: 1.27, y: 1.49)
        layer?.addSublayer(background)
        cover.contentsGravity = .resizeAspect
        background.addSublayer(cover)
        icon.name = "AirPlayIcon"
        icon.strokeColor = NSColor(rgb: 0x717580).cgColor
        icon.fillColor = nil
        icon.lineCap = .round
        triangle.fillColor = icon.strokeColor
        icon.addSublayer(triangle)
        background.addSublayer(icon)
        pill.backgroundColor = NSColor.white.withAlphaComponent(0.72).cgColor
        pill.shadowColor = NSColor(rgb: 0x1b2330).cgColor
        pill.shadowOpacity = 0.08
        pill.shadowOffset = CGSize(width: 0, height: -2)
        pill.shadowRadius = 5
        background.addSublayer(pill)
        loading.textColor = NSColor(rgb: 0x45454b)
        loading.alignment = .center
        loading.wantsLayer = true
        loading.layer?.zPosition = 2
        addSubview(loading)

        spinner.name = "LoadingSpinner"
        for i in 0..<8 {
            let spoke = CALayer()
            spoke.backgroundColor = NSColor(rgb: 0x65666c, alpha: 0.17 + CGFloat(i) * 0.115).cgColor
            spoke.anchorPoint = CGPoint(x: 0.5, y: -0.23 / 0.27)
            spoke.setAffineTransform(CGAffineTransform(rotationAngle: -.pi * CGFloat(i) / 4))
            spinner.addSublayer(spoke)
        }
        background.addSublayer(spinner)
        let spin = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        spin.values = (0..<8).map { -Double.pi * Double($0) / 4 }
        spin.keyTimes = (0...8).map { NSNumber(value: Double($0) / 8) }
        spin.calculationMode = .discrete
        spin.duration = 0.88
        spin.repeatCount = .infinity
        spinner.add(spin, forKey: "spin")

        guard let item, let asset = item.asset as? AVURLAsset else { return }
        artworkTask = Task { [weak self, weak item] in
            guard let image = await ReceiverMedia.artwork(in: asset), !Task.isCancelled,
                  let self, let item, self.playerLayer.player?.currentItem === item else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.cover.contents = image
            self.icon.isHidden = true
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
    }

    private func finishLoading() {
        guard !loading.isHidden else { return }
        artworkTask?.cancel()
        artworkTask = nil
        spinner.removeAllAnimations()
        loading.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        background.removeFromSuperlayer()
        background.contents = nil
        cover.contents = nil
        CATransaction.commit()
    }

    func setAspect(_ mode: String) {
        let gravity: AVLayerVideoGravity = switch mode {
        case "fill": .resizeAspectFill
        case "stretch": .resize
        default: .resizeAspect
        }
        direct.videoGravity = gravity
        playerLayer.videoGravity = gravity
    }

    @discardableResult
    func submit(_ buffer: CVPixelBuffer) -> Bool {
        guard direct.superlayer != nil else { return false }
        let renderer = direct.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return false }
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: buffer) }) != true {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                              formatDescriptionOut: &format) == noErr else { return false }
        }
        guard let format else { return false }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return false }
        sample.sampleAttachments[0][.displayImmediately] = true
        renderer.enqueue(sample)
        if frames == nil && !loading.isHidden { finishLoading() }
        pictureSize = NSSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        return true
    }

    func clear() {
        captions?.attach(nil)
        captions?.text.removeFromSuperlayer()
        captions = nil
        detachFrames()
        pictureSize = nil
        readyObservation = nil
        finishLoading()
        direct.sampleBufferRenderer.flush(removingDisplayedImage: true)
        playerLayer.player = nil
        hud.update("")
    }

    // Convert the shared 64 × 48 mark from top-left to AppKit coordinates.
    private func layoutMark(width: CGFloat, y: CGFloat) {
        let scale = width / 64
        icon.frame = CGRect(x: bounds.midX - width / 2, y: y, width: width, height: width * 0.75)
        icon.lineWidth = 3.3 * scale
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * scale, y: (48 - y) * scale) }
        let screen = CGMutablePath()
        screen.move(to: p(18, 37))
        screen.addLine(to: p(8, 37))
        screen.addQuadCurve(to: p(3, 32), control: p(3, 37))
        screen.addLine(to: p(3, 8))
        screen.addQuadCurve(to: p(8, 3), control: p(3, 3))
        screen.addLine(to: p(56, 3))
        screen.addQuadCurve(to: p(61, 8), control: p(61, 3))
        screen.addLine(to: p(61, 32))
        screen.addQuadCurve(to: p(56, 37), control: p(61, 37))
        screen.addLine(to: p(46, 37))
        icon.path = screen
        let arrow = CGMutablePath()
        arrow.move(to: p(31, 28))
        arrow.addQuadCurve(to: p(33, 28), control: p(32, 26.8))
        arrow.addLine(to: p(46, 44))
        arrow.addQuadCurve(to: p(45, 45.65), control: p(47, 45.65))
        arrow.addLine(to: p(19, 45.65))
        arrow.addQuadCurve(to: p(18, 44), control: p(17, 45.65))
        arrow.closeSubpath()
        triangle.frame = icon.bounds
        triangle.path = arrow
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        captions?.resize(bounds: bounds, scale: window?.backingScaleFactor ?? 2)
        direct.frame = bounds
        if resumeButton.superlayer != nil {
            let d = min(120, max(42, min(bounds.width, bounds.height) * 0.14))
            resumeButton.bounds = CGRect(x: 0, y: 0, width: d, height: d)
            resumeButton.position = CGPoint(x: bounds.midX, y: bounds.midY)
            resumeButton.cornerRadius = d / 2
            let path = CGMutablePath()
            path.move(to: CGPoint(x: d * 0.39, y: d * 0.29))
            path.addLine(to: CGPoint(x: d * 0.73, y: d * 0.50))
            path.addLine(to: CGPoint(x: d * 0.39, y: d * 0.71))
            path.closeSubpath()
            playSymbol.frame = resumeButton.bounds
            playSymbol.path = path
        }
        if !loading.isHidden {
            background.frame = bounds
            cover.frame = background.bounds
            let size = max(960, bounds.width) * 0.0186 * CGFloat(loadingScalePct) / 100
            loading.font = .systemFont(ofSize: size, weight: .medium)
            loading.sizeToFit()
            let width = loading.frame.width + 3.84 * size
            let height = 2.48 * size
            let mark = bounds.width * 0.045
            let gap = bounds.width * 0.017
            let y = icon.isHidden ? bounds.height * 0.08 : bounds.midY - (height + gap + mark) / 2
            pill.frame = CGRect(x: bounds.midX - width / 2, y: y, width: width, height: height)
            pill.cornerRadius = height / 2
            layoutMark(width: bounds.width * 0.06, y: pill.frame.maxY + gap)
            spinner.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            spinner.position = CGPoint(x: pill.frame.minX + 1.63 * size, y: pill.frame.midY)
            for spoke in spinner.sublayers ?? [] {
                spoke.bounds = CGRect(x: 0, y: 0, width: size * 0.1, height: size * 0.27)
                spoke.position = CGPoint(x: size / 2, y: size / 2)
                spoke.cornerRadius = size * 0.05
            }
            loading.setFrameOrigin(NSPoint(x: spinner.position.x + size * 1.08,
                                           y: pill.frame.midY - loading.frame.height / 2))
        }
        CATransaction.commit()
        hud.place(in: bounds)
    }
}

// One main-run-loop deadline per receiving window. Avoid balancing global
// hide/unhide counts, especially when a full-screen Space is torn down.
@MainActor
final class ReceiverCursor {
    static let delay: TimeInterval = 5
    private let interval: TimeInterval
    private let canHide: @MainActor () -> Bool
    private let setHidden: @MainActor (Bool) -> Void
    private var timer: Timer?
    private var hidden = false

    init(delay: TimeInterval = ReceiverCursor.delay,
         canHide: @escaping @MainActor () -> Bool,
         setHidden: @escaping @MainActor (Bool) -> Void = { NSCursor.setHiddenUntilMouseMoves($0) }) {
        interval = delay
        self.canHide = canHide
        self.setHidden = setHidden
    }

    isolated deinit { cancel() }

    func arm() {
        if let timer {
            timer.fireDate = Date(timeIntervalSinceNow: interval)
            return
        }
        cancel()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                guard self.canHide() else { return }
                self.hidden = true
                self.setHidden(true)
            }
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        if hidden {
            setHidden(false)
            hidden = false
        }
    }
}

@MainActor
private final class PlaybackWindow: NSWindow {
    static let standardStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
    override var canBecomeKey: Bool { true }

    private lazy var idleCursor = ReceiverCursor(canHide: { [weak self] in
        guard let self, self.isKeyWindow, self.isVisible, self.isOnActiveSpace,
              self.styleMask.contains(.fullScreen), NSEvent.pressedMouseButtons == 0 else { return false }
        // A second monitor, the Dock or an overlapping window must keep its cursor.
        return NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == self.windowNumber
    })
    private var trackingCursor = false
    private var menuOpen = false

    func observeMenuTracking() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuTrackingChanged), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuTrackingChanged), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    @objc private func menuTrackingChanged(_ notification: Notification) {
        menuOpen = notification.name == NSMenu.didBeginTrackingNotification
        resetCursor()
    }

    func trackFullscreenCursor(_ enabled: Bool) {
        trackingCursor = enabled
        acceptsMouseMovedEvents = enabled
        resetCursor()
    }

    private func resetCursor() {
        guard trackingCursor, isKeyWindow, !menuOpen else { idleCursor.cancel(); return }
        idleCursor.arm()
    }

    override func becomeKey() {
        super.becomeKey()
        resetCursor()
    }

    override func resignKey() {
        idleCursor.cancel()
        super.resignKey()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !menuOpen, event.keyCode == 49,
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           let owner = delegate as? ReceiverWindow, owner.mediaController?.isActive == true {
            if !event.isARepeat {
                (contentView as? ReceiverSurfaceView)?.cancelClick()
                owner.toggleVideo()
            }
            return
        }
        if trackingCursor {
            switch event.type {
            case .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                 .otherMouseDown, .otherMouseUp, .scrollWheel:
                resetCursor()
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func performClose(_ sender: Any?) {
        if !styleMask.contains(.titled), let parent = delegate as? ReceiverWindow {
            _ = parent.windowShouldClose(self)
        } else { super.performClose(sender) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let parent = delegate as? ReceiverWindow,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers == "k" {
            parent.controls()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if styleMask.contains(.fullScreen) { toggleFullScreen(sender) }
        else if let parent = delegate as? ReceiverWindow, parent.pictureInPicture { parent.pictureInPicture = false }
    }
}

private struct Wallpaper: Sendable {
    let url: URL
    let image: CGImage
    let lightPanel: Bool
    private let revision: Revision?

    // A selected file may have been replaced under the same name during a cast.
    private struct Revision: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let date = attributes[.modificationDate] as? Date else { return nil }
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            modified = date
        }
    }

    var isCurrent: Bool {
        guard let revision else { return false }
        return revision == Revision(url) && FileManager.default.isReadableFile(atPath: url.path)
    }

    /// Match Android's 24 × 24 right-side luminance sample, on the image worker.
    private static func isLight(_ image: CGImage) -> Bool {
        let size = 24
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return false }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -36, y: 0, width: 60, height: 24))
        let channels = data.assumingMemoryBound(to: UInt8.self)
        var sum: Double = 0
        for i in stride(from: 0, to: size * size * 4, by: 4) {
            sum += 0.2126 * Double(channels[i]) + 0.7152 * Double(channels[i + 1]) + 0.0722 * Double(channels[i + 2])
        }
        return sum / Double(size * size * 255) >= 0.58
    }

    static func next(source: URL, ordered: [URL], after current: URL?, maxPixels: Int, hdr: Bool) -> Self? {
        var urls = ordered.isEmpty ? [source] : ordered
        if ordered.isEmpty, (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let items = try? FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey],
                                                                     options: [.skipsHiddenFiles])
            urls = (items ?? []).filter { ["jpg", "jpeg", "png", "heif", "heic", "webp", "avif"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        let start = current.flatMap { urls.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        for i in urls.indices {
            if Task.isCancelled { return nil }
            let url = urls[(start + i) % urls.count]
            guard url != current else { continue }
            let revision = Revision(url)
            if let image = read(url, maxPixels: maxPixels, hdr: hdr) {
                return Wallpaper(url: url, image: image, lightPanel: isLight(image), revision: revision)
            }
        }
        return nil
    }

    static func read(_ url: URL, maxPixels: Int, hdr: Bool = false) -> CGImage? {
        guard url.isFileURL,
              let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              file.isRegularFile == true, file.isSymbolicLink != true, (file.fileSize ?? 0) < 80 * 1024 * 1024,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceDecodeRequest: hdr ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR,
            kCGImageSourceShouldAllowFloat: hdr
        ]
        if let result = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) { return result }
        guard hdr, !Task.isCancelled else { return nil }
        options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToSDR
        options[kCGImageSourceShouldAllowFloat] = false
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}
