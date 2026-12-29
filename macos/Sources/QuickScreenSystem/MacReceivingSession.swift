import AppKit
import AVFoundation
import CoreVideo
import Foundation
import Observation
import QuickScreenKit
import VideoToolbox

@MainActor @Observable
public final class MacReceivingSession {
    public let remote = MacReceiverRemote()
    public private(set) var waitingForNetwork = false
    @ObservationIgnored public var endpointChanged: ((DiscoveredDevice?) -> Void)?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    public private(set) var paused = false
    private var requestedHost: String?
    private var requestedPort: UInt16 = 9870
    public let service: MacReceiver
    public let player: ReceiverPlayer
    public let dlna: MacDLNA
    public let air: MacAirPlay
    public private(set) var dlnaReady = false
    public private(set) var airReady = false
    private var protocolName = ""
    @ObservationIgnored private var pendingURL: Task<Void, Never>?
    @ObservationIgnored private var airHandoff: Task<Void, Never>?
    private var pendingSeek: Double?
    private var pendingRate: Float?
    @ObservationIgnored private var hudTicker: Task<Void, Never>?
    @ObservationIgnored private var systemMetrics = ReceiverSystemMetrics()
    @ObservationIgnored private var streamMetrics = ReceiverStreamMetrics()
    @ObservationIgnored private var appliedVolume: Int?
    @ObservationIgnored private var appliedMute: Bool?
    public let display: ReceiverWindow
    private var route = ReceiverDisplayRoute()
    private var mirrorTarget: DisplayTarget?
    private var mirrorFallback: String?
    private var failedMirrorKeys = 0
    private let lastScreenFile: URL
    @ObservationIgnored var readMonitors: @MainActor () -> [ReceiverMonitor] = ReceiverMonitor.connected
    @ObservationIgnored private var displayChange: Task<Void, Never>?
    @ObservationIgnored private var enteredFullscreen = false
    public var monitors: [ReceiverMonitor] { route.monitors }
    public var displayState: DisplayState { route.state }

    private func routeDisplay(fullscreen: Bool = false, select: String? = nil) {
        let config = service.settings
        let previous = route.lastAuto
        let remote = route.remote
        let switchToAuto = route.preference != config.outputScreen && config.outputScreen == "auto"
        route.allowed = config.allowDisplaySelection
        route.preference = config.outputScreen
        route.update(readMonitors(), window: display.window?.frame, enteredFullscreen: fullscreen || switchToAuto)
        if let select, source == "Direct" { _ = route.select(select) }
        service.localScreens = route.monitors.map {
            ["id": $0.id, "label": "\($0.name) · \($0.target.width)×\($0.target.height)"]
        }
        service.updateDisplayState(route.state)
        // Don't renegotiate while mirroring or during a video handoff.
        // clear() resolves the latest preferences once the session ends.
        if source != "AirPlay" && route.remote == nil {
            if mirrorTarget != route.current?.target || !air.isRunning {
                mirrorTarget = route.current?.target
                mirrorFallback = nil
            }
            var effective = config
            if let mirrorFallback { effective.airPlayResolution = mirrorFallback }
            air.configureMirror(.resolve(effective, target: mirrorTarget,
                                         hardwareHEVC: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)))
        }
        display.followsWindow = config.outputScreen == "auto" && route.remote == nil && remote == nil
        let wasUnavailable = display.screenUnavailable
        display.screenID = route.current?.number ?? UInt32.max
        if enabled, let id = route.lastAuto, id != previous || !FileManager.default.fileExists(atPath: lastScreenFile.path) {
            try? Data(id.utf8).write(to: lastScreenFile, options: .atomic)
        }
        if wasUnavailable, !display.screenUnavailable, enabled {
            if player.isActive { display.showMedia(player, fullscreen: display.presentation == .fullscreen) }
            else if source.isEmpty { idle() }
            else { service.requestKeyFrame() }
        }
    }

    private func scheduleDisplayChange(entered: Bool) {
        enteredFullscreen = enteredFullscreen || entered
        displayChange?.cancel()
        displayChange = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self else { return }
            let fullscreen = self.enteredFullscreen && self.display.presentation == .fullscreen
            self.enteredFullscreen = false
            self.routeDisplay(fullscreen: fullscreen)
        }
    }
    public var wallpaper: URL? {
        didSet {
            service.hasLocalWallpaper = wallpaper != nil
            updateStandbyPlaylist()
            idle()
        }
    }
    public var nativeLogo: URL? { didSet { display.standbyLogo = service.logoURL ?? nativeLogo } }
    public let playback = DirectPlayback()
    // SwiftUI observes this snapshot, not the AVPlayer or decoder internals.
    public struct MediaControls: Equatable {
        public let isActive, isPlaying, muted: Bool
        public let volume: Float
        public let position, duration: Double
    }
    public private(set) var controls = MediaControls(isActive: false, isPlaying: false, muted: false,
                                                     volume: 1, position: 0, duration: 0)
    private func refreshControls() {
        let active = player.isActive
        let next = MediaControls(isActive: active, isPlaying: player.isPlaying,
                                 muted: active ? player.muted : playback.muted,
                                 volume: active ? player.volume : playback.volume,
                                 position: player.position, duration: player.duration)
        if controls != next { controls = next }
    }

    public private(set) var frameCount = 0
    public private(set) var source = ""
    public var enabled: Bool { service.endpoint != nil }
    public var status: String {
        if paused { return "已暂停，解锁后恢复" }
        if waitingForNetwork { return "等待局域网恢复" }
        guard enabled else { return "接收已关闭" }
        if service.sending { return "正在发送，暂停接收" }
        if service.reconnecting { return "等待重连" }
        return source.isEmpty ? "等待投屏" : "正在接收 · " + source
    }

    public init(directory: URL, display: ReceiverWindow = ReceiverWindow(), air: MacAirPlay = MacAirPlay()) {
        self.air = air
        self.display = display
        lastScreenFile = directory.appendingPathComponent("last-output")
        let controller = ReceiverPlayer()
        player = controller
        dlna = MacDLNA(player: controller)
        service = MacReceiver(directory: directory)
        service.onPrivacyStop = { [weak self] in self?.stop() }
        display.onPrivacyStop = { [weak self] in self?.stop() }
        display.onToggleDebug = { [weak self] in
            guard let self, !self.service.configurationInvalid else { NSSound.beep(); return }
            var settings = self.service.settings
            settings.debug.toggle()
            do { try self.service.save(settings) }
            catch { NSSound.beep() }
        }
        service.onSettings = { [weak self] in
            self?.applySettings()
            self?.syncServices()
        }
        service.onStart = { [weak self] in
            guard let self else { return }
            // A transient mute belongs to the outgoing session. A reconnect
            // keeps the same mix, a fresh sender uses the saved defaults.
            self.beginDirect()
            self.playback.volume = Float(self.service.settings.volume) / 100
            self.playback.muted = self.service.settings.muted
        }
        service.onResume = { [weak self] in self?.beginDirect() }
        service.onClear = { [weak self] in
            guard let self, self.source == "Direct" else { return }
            self.clear()
        }
        service.onVideo = { [weak self] frame, codec in
            guard let self, self.source == "Direct" else { return }
            if !frame.isCodecConfig {
                self.streamMetrics.video(frame.data.count, codec: codec, key: frame.isKeyFrame, pts: frame.ptsMs)
            }
            self.playback.video(frame.data, codec: codec, key: frame.isKeyFrame,
                                config: frame.isCodecConfig, ptsMs: frame.ptsMs)
        }
        service.makeAudioSink = { [playback] in playback.directAudioSink() }
        service.onAudioDisabled = { [weak self] in
            guard let self, self.source == "Direct" else { return }
            self.playback.disableDirectAudio()
            self.updateHUD()
        }
        service.onAudioBytes = { [weak self] bytes in
            guard let self, self.source == "Direct" else { return }
            self.streamMetrics.audio(bytes, rate: 48000)
        }
        display.onStop = { [weak self] in
            guard let self else { return }
            if self.source.isEmpty && self.display.showingStandby {
                self.service.dismissStandby()
            } else {
                self.endSession()
            }
        }
        service.onSelectDisplay = { [weak self] id in self?.routeDisplay(select: id) }
        display.onDisplayChange = { [weak self] fullscreen in self?.scheduleDisplayChange(entered: fullscreen) }
        route.lastAuto = try? String(contentsOf: lastScreenFile, encoding: .utf8)
        routeDisplay()
        player.canStart = { [weak self] in self?.canReceiveMedia == true }
        dlna.allowTakeover = { [weak self] in self?.service.settings.policy == .lastWins }
        dlna.allowed = { [weak self] in
            guard let self else { return false }
            return self.canReceiveMedia && (self.source != "AirPlay" || self.service.settings.policy == .lastWins)
        }
        player.onStart = { [weak self] in
            guard let self else { return }
            if self.dlna.ownsStream, self.source == "AirPlay" {
                self.air.stop()
                self.pendingURL?.cancel()
                self.pendingURL = nil
            }
            self.begin(self.dlna.ownsStream ? "DLNA" : "AirPlay")
            self.service.setExternal(true)
            self.display.showMedia(self.player, fullscreen: self.display.presentation == .fullscreen)
            self.syncServices()
        }
        player.onEnd = { [weak self] in
            guard let self, self.source == "DLNA" || self.source == "AirPlay" else { return }
            self.clear()
        }
        playback.onAudioChange = { [weak self] in self?.refreshControls() }
        player.onChange = { [weak self] in
            guard let self else { return }
            self.refreshControls()
            guard self.player.isActive else { return }
            self.display.setNativeCaptions(self.player.selectedSubtitle != nil)
            self.updateHUD()
            guard self.source == "AirPlay" else { return }
            self.air.updatePlayback(position: self.player.reportPosition, duration: self.player.duration,
                                    rate: self.player.isPlaying ? self.player.rate : 0,
                                    ready: self.player.isReady, buffering: self.player.isBuffering)
        }
        air.waitForDecoder = { [weak self] in await self?.playback.waitForInputSlot() }
        air.onVideo = { [weak self] bytes, key, pts in self?.mirror(bytes, .h264, key, pts) }
        air.onHEVC = { [weak self] bytes, key, pts in self?.mirror(bytes, .h265, key, pts) }
        air.onPCM = { [weak self] bytes, rate, channels in
            guard let self, self.acceptMirror() else { return }
            self.streamMetrics.audio(bytes.count, rate: rate)
            self.playback.pcm(bytes, sampleRate: rate, channels: channels)
        }
        air.onEnd = { [weak self] in self?.endAirPlay() }
        air.onURL = { [weak self] in self?.openAirPlay($0) }
        air.onSeek = { [weak self] time in
            guard let self else { return }
            if self.pendingURL != nil { self.pendingSeek = time }
            else if self.source == "AirPlay" { self.player.seek(time) }
        }
        air.onRate = { [weak self] rate in
            guard let self else { return }
            if self.pendingURL != nil { self.pendingRate = rate }
            else if self.source == "AirPlay" { self.adjustRate(rate) }
        }
        air.onVolume = { [weak self] level in
            guard let self, self.source == "AirPlay" else { return }
            self.playback.volume = level
            self.player.volume = level
        }
        playback.onNeedsKeyFrame = { [weak self] in self?.service.requestKeyFrame() }
        playback.onDropped = { [weak self] pts in self?.streamMetrics.drop(pts) }
        playback.onDecodeFailure = { [weak self] in self?.streamMetrics.decodeFailures += 1 }
        playback.onKeyDecodeFailure = { [weak self] in
            guard let self, self.source == "AirPlay", !self.player.isActive, self.frameCount == 0 else { return }
            self.failedMirrorKeys += 1
        }
        playback.onDecoded = { [weak self] pts, time, hardware in
            self?.streamMetrics.decoded(pts, time: time, hardware: hardware)
        }
        playback.onFrame = { [weak self] image in self?.submit(image) }
    }

    private var canReceiveMedia: Bool {
        enabled && !service.sending && !paused && !service.requiresPin &&
            (!service.connected || service.settings.policy == .lastWins)
    }

    private func acceptMirror() -> Bool {
        guard airReady, canReceiveMedia, !player.isActive || source != "AirPlay" else { return false }
        if source != "AirPlay" {
            if player.isActive { player.stop() }
            begin("AirPlay")
            service.setExternal(true)
            if service.settings.showStandby { display.standbyPIN = nil }
            else if airHandoff == nil { display.hideForSourceChange() }
        }
        return true
    }

    private func mirror(_ data: Data, _ codec: VideoCodec, _ key: Bool, _ pts: UInt32) {
        guard acceptMirror() else { return }
        if airHandoff != nil { cancelHandoff() }
        // Audio can arrive first. Only start the video preview on the first video packet.
        if frameCount == 0 && (display.window == nil || display.showingStandby) {
            display.show(player: nil, fullscreen: display.presentation == .fullscreen)
        }
        streamMetrics.video(data.count, codec: codec, key: key, pts: pts)
        playback.mirrorVideo(data, codec: codec, key: key, ptsMs: pts)
    }

    private func adjustRate(_ value: Float) {
        if value == 0 { player.pause() }
        else { player.rate = value; player.resume() }
    }

    private func openAirPlay(_ url: URL) {
        guard airReady, canReceiveMedia else { return }
        pendingURL?.cancel()
        pendingSeek = nil
        pendingRate = nil
        pendingURL = Task { [weak self] in
            guard let self else { return }
            let local = self.air.isLocalPlaylist(url)
            let checked = local ? url : await self.player.validatedURL(url)
            guard !Task.isCancelled else { return }
            self.pendingURL = nil
            guard let checked, self.airReady, self.canReceiveMedia else { return }
            if local, let port = self.air.port {
                self.player.playAirPlayPlaylist(checked, port: port)
            } else { self.player.play(checked) }
            if let time = self.pendingSeek { self.player.seek(time) }
            if let rate = self.pendingRate { self.adjustRate(rate) }
        }
    }

    private func endAirPlay() {
        pendingURL?.cancel()
        pendingURL = nil
        guard source == "AirPlay" else { return }
        if player.isActive { player.stop() } else { clear() }
    }

    private func beginDirect() {
        let replacingAirPlay = source == "AirPlay" || pendingURL != nil
        source = "Direct"
        player.stop()
        if replacingAirPlay { air.stop() }
        endAirPlay()
        service.setExternal(false)
        begin("Direct")
        display.show(player: nil, fullscreen: display.presentation == .fullscreen)
        syncServices()
    }

    private func begin(_ name: String) {
        failedMirrorKeys = 0
        if name != "AirPlay" || player.isActive { cancelHandoff() }
        playback.stop()
        remote.revoke()
        source = name
        routeDisplay()
        route.casting = true
        display.alwaysOnTop = service.settings.alwaysOnTop
        streamMetrics = ReceiverStreamMetrics()
        frameCount = 0
        updateHUD()
    }

    private func submit(_ image: CVPixelBuffer) {
        guard enabled, !source.isEmpty, !service.sending else { return }
        if display.window == nil || display.showingStandby {
            display.show(player: nil, fullscreen: display.presentation == .fullscreen)
        }
        guard display.display(image) else {
            streamMetrics.displayRefusals += 1
            streamMetrics.drop()
            return
        }
        frameCount += 1
        if frameCount == 1 { updateHUD() }
    }

    private func cancelHandoff() {
        airHandoff?.cancel()
        airHandoff = nil
    }

    // iOS can end mirroring before starting the movie, and vice versa.
    // Release the media immediately, but keep the native Space or PiP window
    // during that short gap. Audio-only packets do not extend the deadline.
    private func prepareHandoff() {
        cancelHandoff()
        guard source == "AirPlay", air.isRunning, canReceiveMedia, !service.settings.showStandby,
              display.presentation != .window, display.window != nil else { return }
        display.show(player: nil, fullscreen: display.presentation == .fullscreen)
        airHandoff = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            guard let self else { return }
            self.airHandoff = nil
            if self.source.isEmpty { self.idle() }
            else if self.source == "AirPlay", !self.player.isActive, self.frameCount == 0,
                    !self.service.settings.showStandby { self.display.hideForSourceChange() }
        }
    }

    private func clear() {
        if source == "AirPlay", frameCount == 0, failedMirrorKeys >= 2 {
            let mode = air.mirrorMode
            let long = max(mode.width, mode.height), short = min(mode.width, mode.height)
            if long > 3840 || short > 2160 { mirrorFallback = "4k" }
            else if long > 1920 || short > 1080 { mirrorFallback = "1080p" }
        }
        failedMirrorKeys = 0
        prepareHandoff()
        remote.revoke()
        source = ""
        if route.remote != nil { display.hideForSourceChange() }
        route.casting = false
        routeDisplay()
        player.stop()
        updateHUD()
        streamMetrics = ReceiverStreamMetrics()
        frameCount = 0
        playback.stop()
        service.setExternal(false)
        syncServices()
    }

    public func applyPreferredDisplayMode() {
        display.select(service.settings.preferredDisplayMode)
    }

    private func updateStandbyPlaylist() {
        let uploads = service.wallpaperURLs
        let usePhotos = uploads.isEmpty && wallpaper == nil && service.settings.template == "minimal"
        let playlist = usePhotos ? ReceiverMedia.landscapePhotos : uploads
        if display.standbyWallpaperURLs != playlist { display.standbyWallpaperURLs = playlist }
    }

    private func applySettings() {
        let config = service.settings
        let previous = display.standbyStyle
        if config.airPlayResolution != previous.airPlayResolution || config.airPlayFPS != previous.airPlayFPS {
            mirrorFallback = nil
            failedMirrorKeys = 0
        }
        routeDisplay()
        updateStandbyPlaylist()
        if previous != config { display.standbyStyle = config }
        if previous.preferredDisplayMode != config.preferredDisplayMode {
            applyPreferredDisplayMode()
        }
        display.standbyManagementURL = service.guideURL
        display.standbyLogo = service.logoURL ?? nativeLogo
        display.aspect = config.aspect
        if previous.alwaysOnTop != config.alwaysOnTop { display.alwaysOnTop = config.alwaysOnTop }
        if appliedVolume != config.volume {
            appliedVolume = config.volume
            playback.volume = Float(config.volume) / 100
            player.volume = playback.volume
        }
        if appliedMute != config.muted {
            appliedMute = config.muted
            playback.muted = config.muted
            player.muted = config.muted
        }
        updateHUD()
    }

    private func updateHUD() {
        let idle = source.isEmpty
        guard service.settings.debug, enabled, !paused, !service.sending,
              !idle || display.showingStandby, !service.reconnecting || idle else {
            hudTicker?.cancel()
            hudTicker = nil
            if !display.debugText.isEmpty { display.debugText = "" }
            return
        }
        if hudTicker == nil {
            hudTicker = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    self.updateHUD()
                }
            }
        }
        var values = systemMetrics.lines(window: display.window, host: service.endpoint?.host ?? "")
        if let target = route.current?.target {
            let mode = switch display.presentation {
            case .window: "窗口"
            case .fullscreen: "全屏"
            case .pip: "画中画"
            }
            let policy = route.remote != nil ? "发送端选择" :
                route.preference == "auto" ? "自动" : route.preference == "primary" ? "主屏" : "指定"
            values[0] += " | 目标屏幕 \(target.width)×\(target.height) · 逻辑 \(target.logicalWidth)×\(target.logicalHeight) · \(mode) · \(policy)"
        }
        if idle {
            values.append(status)
        } else if player.isActive {
            values += player.mediaHUD(source: source)
        } else {
            if let hardware = streamMetrics.hardware {
                values[6] += hardware ? " · 当前硬解" : " · 当前软解"
            } else if streamMetrics.hardwareRequestFailed {
                values[6] += " · 硬解请求失败，使用兼容解码"
            } else if frameCount > 0 {
                values[6] += " · 解码方式未知"
            }
            let direct = source == "Direct" ? service : nil
            values += streamMetrics.lines(direct: direct, picture: display.pictureSize, output: frameCount,
                                          playback: direct?.audioEnabled == true ? playback.playbackStats : nil,
                                          catchup: playback.videoCatchupDrops)
        }
        var text = ReceiverHUD.text(values, standby: idle, direct: source == "Direct" && !player.isActive,
                                    startup: source == "AirPlay" ? player.startupHUD : nil)
        if airReady && (idle || (source == "AirPlay" && !player.isActive)) {
            let mode = air.mirrorMode
            text += "\n镜像协商: 声明 \(mode.width)×\(mode.height) @\(mode.fps) fps"
            if mirrorFallback != nil { text += " · 解码兼容回退" }
            if !idle, frameCount > 0, let size = display.pictureSize, size.width > 0, size.height > 0 {
                let w = Int(size.width), h = Int(size.height)
                text += " | 实收 \(w)×\(h)"
                if let target = route.current?.target {
                    let fit = min(Double(target.width) / size.width, Double(target.height) / size.height)
                    text += String(format: " · 适配目标屏 %.2f×", fit)
                }
                if w != mode.width || h != mode.height { text += " · 发送尺寸不同" }
            }
        }
        if display.debugText != text { display.debugText = text }
    }

    private var syncing = false
    private func syncServices() {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        let settings = service.settings
        let allowed = canReceiveMedia && requestedHost == nil
        let renamed = settings.broadcastName != protocolName
        protocolName = settings.broadcastName
        let dlnaLocked = source == "DLNA" && settings.policy == .firstLocked
        if renamed || !allowed || !settings.airPlay || dlnaLocked {
            airReady = false
            air.stop()
            endAirPlay()
        }
        if renamed || !allowed || !settings.dlna {
            dlna.stop()
        }
        if allowed, let d = service.endpoint {
            if settings.airPlay && !air.isRunning && !dlnaLocked {
                try? air.start(name: settings.broadcastName)
            }
            if settings.dlna && dlna.controlURL == nil {
                try? dlna.start(name: settings.broadcastName, host: d.host, id: d.id)
            }
        }
        airReady = air.isRunning
        dlnaReady = dlna.controlURL != nil
        idle()
    }

    public func setSending(_ active: Bool) {
        guard active != service.sending else { return }
        service.setSending(active)
        syncServices()
    }

    public func endSession() {
        let restartAir = source == "AirPlay"
        if restartAir { air.stop(); endAirPlay() }
        if service.connected { service.disconnect() }
        if player.isActive { player.stop() }
        if !source.isEmpty { clear() }
        cancelHandoff()
        syncServices()
    }

    private func idle() {
        guard source.isEmpty else { return }
        if airHandoff != nil {
            if airReady, canReceiveMedia, !service.settings.showStandby,
               display.presentation != .window { return }
            cancelHandoff()
        }
        if !paused, let d = service.endpoint, !service.sending,
           service.settings.showStandby {
            display.alwaysOnTop = service.settings.alwaysOnTop
            display.standbyManagementURL = service.guideURL
            display.standbyPIN = service.temporaryPin
            display.standbyAirPlay = airReady
            display.standby(name: d.roomName, code: d.quickConnectCode ?? "", host: "\(d.host):\(d.port)",
                            fullscreen: display.presentation == .fullscreen, wallpaper: wallpaper)
        } else if enabled && !paused && !service.sending {
            display.hideForSourceChange()
        } else {
            display.hide()
        }
        updateHUD()
    }

    public func pauseForLock() {
        if enabled || waitingForNetwork { paused = true }
        monitor?.cancel()
        monitor = nil
        waitingForNetwork = false
        endpointChanged?(nil)
        service.stop()
        clear()
    }

    public func resumeAfterLock() throws {
        guard paused else { return }
        paused = false
        do { try start(host: requestedHost, port: requestedPort) }
        catch {
            if requestedHost == nil { waitingForNetwork = true; observeNetwork() }
            else { throw error }
        }
    }

    public func start(host: String? = nil, port: UInt16 = 9870) throws {
        guard !enabled else { return }
        if let host { try service.start(host: host, port: port) }
        else { try service.startLAN() }
        applySettings()
        applyPreferredDisplayMode()
        requestedHost = host
        requestedPort = port
        paused = false
        waitingForNetwork = false
        syncServices()
        endpointChanged?(service.endpoint)
        if host == nil { observeNetwork() }
    }

    private func observeNetwork() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self else { return }
                self.networkChanged(address: try? ReceiverAdvertisement.address())
            }
        }
    }

    func networkChanged(address: String?) {
        guard !paused, requestedHost == nil, enabled || waitingForNetwork else { return }
        if enabled, service.endpoint?.host != address {
            service.stop()
            clear()
            endpointChanged?(nil)
            waitingForNetwork = true
        }
        if address != nil, waitingForNetwork { try? start() }
        if airReady && !air.isRunning { syncServices() }
    }

    isolated deinit { displayChange?.cancel(); hudTicker?.cancel(); monitor?.cancel(); pendingURL?.cancel() }

    public func refresh() { routeDisplay(); syncServices() }

    public func stop() {
        monitor?.cancel()
        monitor = nil
        waitingForNetwork = false
        endpointChanged?(nil)
        paused = false
        service.stop()
        clear()
    }
}
