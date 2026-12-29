import Foundation
import CoreBridge
import QuickScreenKit
import Observation
import VideoToolbox

/// One foreground receiver. Session identifiers and sender names never enter the standby UI.
@MainActor @Observable
public final class MacReceiver {
    public private(set) var endpoint: DiscoveredDevice?
    public private(set) var connected = false
    public private(set) var reconnecting = false
    public private(set) var codec: VideoCodec = .h264
    public private(set) var mode = ""
    public private(set) var width = 0
    public private(set) var height = 0
    @ObservationIgnored public var onVideo: ((ReceivedMediaFrame, VideoCodec) -> Void)?
    @ObservationIgnored public var onAudio: ((ReceivedMediaFrame) -> Void)?
    @ObservationIgnored var makeAudioSink: (() -> (@Sendable (Data, UInt32) -> Void))?
    @ObservationIgnored var onAudioDisabled: (() -> Void)?
    @ObservationIgnored var onAudioBytes: ((Int) -> Void)?
    @ObservationIgnored private var audioReader: Task<Void, Never>?
    @ObservationIgnored private var audioGeneration: UInt64 = 0
    @ObservationIgnored public var onClear: (() -> Void)?
    @ObservationIgnored var onResume: (() -> Void)?
    @ObservationIgnored public var onStart: (() -> Void)?
    @ObservationIgnored private var reader: Task<Void, Never>?
    private let diagnosticDecoder = ReceiverDiagnosticDecoder()
    private let directory: URL
    private var session: String?
    private(set) var audioEnabled = false
    func linkStats() -> RustDirectReceiver.LinkStats? { direct?.linkStats() }
    @ObservationIgnored private var bootstrap: ReceiverHTTP?
    private let announcement = ReceiverAdvertisement()
    private var direct: RustDirectReceiver?

    public enum DisplayMode: String, Codable, CaseIterable, Sendable {
        case window, fullscreen, pip
    }

    public struct Settings: Codable, Equatable, Sendable {
        public var name = "QuickScreen Mac"
        // Keep the old presentation key readable by pre-1.1.21 clients. Older
        // settings encoded both visibility and fullscreen in this single field.
        public var presentation = "silent"
        private var displayMode: DisplayMode?
        public var preferredDisplayMode: DisplayMode {
            get { displayMode ?? (presentation == "silent" ? .window : .fullscreen) }
            set {
                displayMode = newValue
                if !showStandby { presentation = newValue == .fullscreen ? "fullscreen" : "silent" }
            }
        }
        public var showStandby: Bool {
            get { presentation == "standby" }
            set {
                let mode = preferredDisplayMode
                displayMode = mode
                presentation = newValue ? "standby" : (mode == .fullscreen ? "fullscreen" : "silent")
            }
        }
        public var diagnostics = false
        public var airPlay = true
        public var airPlayResolution = "auto"
        public var airPlayFPS = "auto"
        public var dlna = true
        public var dynamicPin = false
        public var debug = false
        public var alwaysOnTop = false
        public var outputScreen = "auto"
        public var allowDisplaySelection = false
        public var muted = false
        public var volume = 100
        public var loadingScalePct = 50
        public var wallpaper4K = true
        public var wallpaperHDR = true
        public var wallpaperMotion = "both"
        public var standbyClock = true
        public var standbyDate = true
        public var standbyGuide = true
        public var wallpaperInterval = 15
        public var logoVisible = true
        public var logoHeightDp = 56
        public var companyName = "QuickScreen"
        public var titleFontSizeSp = 32
        public var roomFontSizeSp = 22
        public var customBroadcastName = ""
        public var broadcastName: String {
            let override = customBroadcastName.trimmingCharacters(in: .whitespacesAndNewlines)
            return override.isEmpty ? name : override
        }
        public var cardTheme = "dark"
        public var infoAlign = "left"
        public var clock24h = true
        public var timeFontSizeSp = 54
        public var dateFontSizeSp = 16
        public var showWifiHint = true
        public var wifiSsid = ""
        public var wifiPassword = ""
        public var showQuickCode = true
        public var welcomeNotice = "支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏"
        public var panelWidthPct = 38
        public var panelMarginTopDp = 32
        public var panelMarginBottomDp = 32
        public var panelMarginLeftDp = 24
        public var panelMarginRightDp = 32
        public var panelBgOpacityPct = 78
        public var qrSizeDp = 30
        public var qrShowText = true
        public var hideStandbyQr = false
        public var fitMode = "cover"
        public var oledPixelShift = false
        public var keepScreenOn = true
        public var controlPort: UInt16 = 9870
        public var webPort: UInt16 = 9980
        public var aspect = "fit"
        public var template = "minimal"
        public var pin: String?
        public var policy: PreemptionPolicy = .lastWins
        public init() {}
    }

    public private(set) var settings: Settings
    public private(set) var temporaryPin: String?
    public var requiresPin: Bool { settings.dynamicPin || settings.pin != nil }
    private var currentPin: String? { settings.dynamicPin ? temporaryPin : settings.pin }
    public private(set) var configurationInvalid = false
    public private(set) var standbySaveFailed = false

    private func rotatePin() {
        temporaryPin = settings.dynamicPin ? String(format: "%04d", Int.random(in: 0...9999)) : nil
    }
    @ObservationIgnored private var admin: ReceiverHTTP?
    @ObservationIgnored private var adminToken = ""
    @ObservationIgnored private var expiry: Task<Void, Never>?

    private var media: ReceiverMedia
    var hasLocalWallpaper = false
    public var wallpaperURLs: [URL] { media.wallpapers }
    public var logoURL: URL? { media.logoURL }
    var guideURL: URL? {
        guard let d = endpoint, let port = d.webPort else { return nil }
        return URL(string: "http://\(d.host):\(port)/guide")
    }

    public init(directory: URL) {
        media = ReceiverMedia(directory: directory)
        self.directory = directory
        settings = Settings()
        let file = directory.appendingPathComponent("settings.json")
        do {
            let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
            guard let fields = saved as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
            let merged = defaults.merging(fields) { _, new in new }
            let loaded = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: merged))
            try Self.validate(loaded)
            settings = loaded
        } catch CocoaError.fileReadNoSuchFile { }
        catch { configurationInvalid = true }
    }

    private static func validate(_ value: Settings) throws {
        if let pin = value.pin, pin.utf8.count != 4 || !pin.utf8.allSatisfy({ (48...57).contains($0) }) {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        guard ["silent","fullscreen","standby"].contains(value.presentation),
              value.outputScreen == "auto" || value.outputScreen == "primary" ||
                  (value.outputScreen.count == 32 && value.outputScreen.allSatisfy(\.isHexDigit)),
              ["none", "pan", "breathe", "both"].contains(value.wallpaperMotion),
              ["classic", "minimal", "meeting"].contains(value.template),
              ["fit", "fill", "stretch"].contains(value.aspect),
              ["auto", "1080p", "2k", "4k", "5k"].contains(value.airPlayResolution),
              ["auto", "30", "60"].contains(value.airPlayFPS),
              (40...120).contains(value.loadingScalePct),
              (0...100).contains(value.volume), value.wallpaperInterval == 0 || (5...3600).contains(value.wallpaperInterval),
              ["dark", "light", "auto"].contains(value.cardTheme),
              ["left", "center"].contains(value.infoAlign),
              value.controlPort >= 1024, value.webPort >= 1024, value.controlPort != value.webPort,
              ["cover", "contain"].contains(value.fitMode),
              (24...160).contains(value.logoHeightDp), (18...64).contains(value.titleFontSizeSp),
              (16...48).contains(value.roomFontSizeSp), (32...96).contains(value.timeFontSizeSp),
              (12...32).contains(value.dateFontSizeSp), (24...58).contains(value.panelWidthPct),
              [value.panelMarginTopDp, value.panelMarginBottomDp, value.panelMarginLeftDp,
               value.panelMarginRightDp].allSatisfy({ (0...96).contains($0) }),
              (0...100).contains(value.panelBgOpacityPct), (24...180).contains(value.qrSizeDp),
              value.companyName.count <= 120, value.welcomeNotice.count <= 240,
              value.wifiSsid.count <= 64, value.wifiPassword.count <= 64,
              value.customBroadcastName.utf8.count <= 48,
              !value.customBroadcastName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.name.utf8.count <= 48,
              !value.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw CocoaError(.validationMissingMandatoryProperty) }
    }

    public func save(_ value: Settings) throws {
        try Self.validate(value)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("settings.json"), options: .atomic)
        configurationInvalid = false
        standbySaveFailed = false
        let rotate = settings.dynamicPin != value.dynamicPin
        settings = value
        if rotate, endpoint != nil { rotatePin() }
        applySettings()
        onSettings?()
        updateDiagnostics()
    }

    func dismissStandby() {
        guard settings.showStandby else { return }
        var next = settings
        next.showStandby = false
        do {
            guard !configurationInvalid else { throw CocoaError(.fileReadCorruptFile) }
            try save(next)
        } catch {
            // Respect the close even if the preference cannot be persisted.
            standbySaveFailed = true
            settings = next
            onSettings?()
        }
    }

    var onPrivacyStop: (() -> Void)?

    private func closeAdmin() {
        expiry?.cancel()
        adminToken = ""
        admin?.stop()
        admin = nil
    }

    public func settingsURL() async throws -> URL {
        closeAdmin()
        let token = UUID().uuidString + UUID().uuidString
        adminToken = token
        let admin = try ReceiverHTTP(host: "127.0.0.1", port: 0, mediaToken: token) { [weak self] request in
            guard let self, token == self.adminToken else { return .init(403) }
            if request.line == "GET / HTTP/1.1" {
                return .init(200, Data(Self.page.utf8), mime: "text/html")
            }
            guard request.headers["authorization"] == "Bearer " + token else { return .init(403) }
            if request.line == "GET /api/v1/media/qr HTTP/1.1" {
                guard let url = self.guideURL, let image = ReceiverGuide.qr(url),
                      let png = ReceiverMedia.png(image) else { return .init(404) }
                return .init(200, png, mime: "image/png")
            }
            let prefix = "GET /api/v1/media/thumbnail/"
            if request.line.hasPrefix(prefix), request.line.hasSuffix(" HTTP/1.1") {
                let id = String(request.line.dropFirst(prefix.count).dropLast(9))
                guard let data = request.preview ?? self.media.thumbnail(id) else { return .init(404) }
                return .init(200, data, mime: "image/png")
            }
            guard request.headers["origin"] == "http://" + (request.headers["host"] ?? "") else { return .init(403) }
            if request.line == "POST /api/v1/stop HTTP/1.1" {
                if let stop = self.onPrivacyStop { stop() } else { self.stop() }
                return .init(200, Data("{}".utf8))
            }
            do {
                if request.line == "POST /api/v1/config HTTP/1.1" {
                    guard let patch = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                          var config = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self.settings)) as? [String: Any]
                    else { return .init(400) }
                    if patch["presentation"] != nil && patch["displayMode"] == nil {
                        config.removeValue(forKey: "displayMode")
                    }
                    config.merge(patch) { _, new in new }
                    var next = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: config))
                    try Self.validate(next)
                    if patch["displayMode"] != nil {
                        guard let raw = patch["displayMode"] as? String, let mode = DisplayMode(rawValue: raw) else {
                            return .init(400)
                        }
                        next.preferredDisplayMode = mode
                    }
                    try self.save(next)
                } else if request.line != "POST /api/v1/status HTTP/1.1" {
                    guard try self.media.change(request.line, body: request.body, preview: request.preview) else { return .init(404) }
                    self.onSettings?()
                }
                var config = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self.settings)) as? [String: Any] ?? [:]
                config["displayMode"] = self.settings.preferredDisplayMode.rawValue
                config.removeValue(forKey: "pin")
                config.removeValue(forKey: "wifiPassword")
                config["hasWifiPassword"] = !self.settings.wifiPassword.isEmpty
                config["quickCode"] = self.endpoint?.quickConnectCode ?? ""
                config["requiresPin"] = self.settings.pin != nil
                config["logoID"] = self.media.logoID as Any? ?? NSNull()
                config["wallpaperIDs"] = self.media.wallpaperIDs
                config["stockIDs"] = self.hasLocalWallpaper ? [] : ReceiverMedia.landscapePhotos.map(\.lastPathComponent)
                config["guideURL"] = self.guideURL?.absoluteString ?? ""
                // This list belongs only to authenticated, loopback-only settings.
                config["localScreens"] = localScreens
                config["activeControlPort"] = self.endpoint?.port ?? 0
                config["activeWebPort"] = self.endpoint?.webPort ?? 0
                config["enabled"] = self.endpoint != nil
                config["busy"] = self.busy
                return .init(200, try JSONSerialization.data(withJSONObject: config))
            } catch { return .init(400) }
        }
        self.admin = admin
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(600)) } catch { return }
            self?.closeAdmin()
        }
        return URL(string: "http://127.0.0.1:\(admin.port)/#\(token)")!
    }

    @ObservationIgnored public var onSettings: (() -> Void)?

    private func applySettings() {
        direct?.updatePolicy(pin: currentPin, preemptionPolicy: sending ? .firstLocked : settings.policy)
        endpoint?.requiresPin = requiresPin
        endpoint?.preemptionPolicy = settings.policy
        endpoint?.roomName = settings.broadcastName
        advertise()
    }

    public private(set) var sending = false
    public func requestKeyFrame() { direct?.requestKeyFrame() }
    private var external = false
    public var busy: Bool { connected || sending || external }
    public func disconnect() {
        direct?.forceDisconnect()
        clear()
    }

    func setExternal(_ active: Bool) {
        external = active
        direct?.setExternalBusy(active || sending ? "QuickScreen" : nil)
        if active && connected {
            direct?.preemptActive(byClientName: "QuickScreen")
            clear()
        }
        updateDiagnostics()
        advertise()
    }

    private func updateDiagnostics() {
        guard let direct, let id = endpoint?.id else { return }
        let enabled = settings.diagnostics && !sending && !external
        if enabled {
            direct.attachDiagnosticDecoder()
            diagnosticDecoder.start(direct)
        } else {
            diagnosticDecoder.stop()
        }
        direct.setDiagnostics(id: id, allowed: enabled)
    }

    public func setSending(_ active: Bool) {
        sending = active
        if active { direct?.forceDisconnect(); clear() }
        applySettings()
        setExternal(false)
    }

    var localScreens: [[String: String]] = []
    private(set) var displayState = DisplayState(current: nil)
    var onSelectDisplay: ((String) -> Void)?

    func updateDisplayState(_ state: DisplayState) {
        guard state != displayState else { return }
        displayState = state
        if let json = try? JSONEncoder().encode(state) { direct?.setDisplayStateJSON(json) }
        advertise()
    }

    private func advertise() {
        endpoint?.displayPixels = displayState.current.map { "\($0.width)x\($0.height)@\($0.hz)" }
        // max_res describes the current output. Codec ceilings stay valid if
        // the authenticated session later moves to a different display.
        let avc = DeviceResolutionSpec(width: 3840, height: 2160)
        let hevc = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? DisplayTarget.pixelLimit : avc
        let fit = displayState.current?.fit(cap: hevc)
        endpoint?.maxResolution = fit.map { "\($0.width)x\($0.height)@\($0.hz)" } ?? "3840x2160@60"
        endpoint?.codecCapabilities = "h265:\(hevc.width)x\(hevc.height)@60,h264:3840x2160@60"
        endpoint?.isBusy = busy
        announcement.update(endpoint)
    }

    public func startLAN() throws {
        let host = try ReceiverAdvertisement.address()
        if settings.controlPort != 9870 || settings.webPort != 9980 {
            try start(host: host)
            return
        }
        for candidate: UInt16 in [9870, 9970, 9971, 9972, 9973] {
            do { try start(host: host, port: candidate); return }
            catch CoreFFIError.receiverStartFailed { continue }
            catch let error as POSIXError where error.code == .EADDRINUSE { continue }
        }
        throw POSIXError(.EADDRINUSE)
    }

    public func start(host: String, port requested: UInt16? = nil) throws {
        let port = requested ?? settings.controlPort
        let webPort: UInt16
        if port == 0 { webPort = 0 }
        else if requested != nil && (9970...9973).contains(port) { webPort = port + 110 }
        else { webPort = settings.webPort }
        guard direct == nil else { return }
        guard !configurationInvalid else { throw CocoaError(.fileReadCorruptFile) }
        rotatePin()
        let rx = try RustDirectReceiver(bindIP: host, tcpPort: port, pin: currentPin, preemptionPolicy: settings.policy, identityDirectory: directory)
        guard let json = try? JSONEncoder().encode(displayState), rx.setDisplayStateJSON(json),
              let fingerprint = rx.certSha256 else { rx.stop(); throw CoreFFIError.receiverStartFailed }
        let api = try ReceiverHTTP(host: host, port: webPort) { [weak self] req in
            guard let self, let d = self.endpoint else { return .init(404) }
            if req.line == "GET /guide HTTP/1.1" {
                let page = ReceiverGuide.page(name: d.roomName,
                    code: self.settings.showQuickCode ? d.quickConnectCode ?? "" : "",
                    airPlay: self.settings.airPlay && !self.requiresPin)
                return .init(200, page, mime: "text/html")
            }
            guard req.line == "GET /api/v1/bootstrap HTTP/1.1" else { return .init(404) }
            var payload: [String: Any] = [
                "device_id": d.id, "room_name": self.settings.broadcastName, "lan_ip": d.host,
                "control_port": d.port, "web_port": d.webPort ?? 0, "app_version": d.appVersion,
                "cast_state": self.sending ? "BUSY" : (self.connected || self.external) ? "CASTING" : "IDLE",
                "max_res": d.maxResolution, "codec_caps": d.codecCapabilities, "supported_codecs": ["h264", "h265"],
                "diagnostics_supported": true, "diagnostics_v1": self.settings.diagnostics && !self.busy,
                "diagnostics_pin_required": d.requiresPin, "platform": "macos"
            ]
            payload["display_px"] = d.displayPixels
            return .init(200, (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
        }
        bootstrap = api
        let id = "qs-" + fingerprint.prefix(24)
        endpoint = DiscoveredDevice(id: String(id), roomName: settings.broadcastName,
                                    host: host, port: rx.tcpPort, webPort: api.port,
                                    appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development")
        direct = rx
        setSending(sending)
        reader = Task.detached(priority: .userInitiated) { [weak self] in
            var active = false
            while !Task.isCancelled {
                if let event = rx.pollEventJSON(timeoutMs: active ? 0 : 300) {
                    guard let self, await self.direct === rx else { return }
                    active = await self.consume(event, owner: rx)
                    continue
                }
                if active, let video = rx.pollVideoFrame(timeoutMs: 2) {
                    await self?.deliver(rx, video: video)
                }
            }
        }
    }

    private struct Event: Decodable {
        let type: String
        let id: String?
        let session_id, selected_codec, mode: String?
        let width, height: Int?
        let audio_enabled, enabled: Bool?
    }

    private func consume(_ raw: String, owner: RustDirectReceiver) -> Bool {
        guard owner === direct, !sending else { return false }
        guard let e = try? JSONDecoder().decode(Event.self, from: Data(raw.utf8)) else { return connected }
        if e.type == "session_started", let id = e.session_id, let name = e.selected_codec,
           let selected = VideoCodec(rawValue: name) {
            clear()
            session = id
            codec = selected
            connected = true
            advertise()
            audioEnabled = e.audio_enabled == true
            onStart?()
            startAudioReader()
        }
        guard e.session_id == session, connected else { return connected }
        switch e.type {
        case "session_started", "mode_switched":
            mode = e.mode ?? mode
            width = e.width ?? width
            height = e.height ?? height
        case "select_display":
            if !reconnecting, settings.allowDisplaySelection, let id = e.id,
               displayState.choices.contains(where: { $0.id == id }) { onSelectDisplay?(id) }
        case "audio_changed":
            let enabled = e.enabled == true
            if enabled != audioEnabled {
                audioEnabled = enabled
                if enabled { startAudioReader() }
                else { cancelAudioReader(); onAudioDisabled?() }
            }
        case "grace_started": reconnecting = true; cancelAudioReader(); onClear?()
        case "session_resumed": reconnecting = false; (onResume ?? onStart)?(); startAudioReader(); direct?.requestKeyFrame()
        case "session_ended": clear()
        default: break
        }
        return connected
    }

    private func deliver(_ owner: RustDirectReceiver, video: ReceivedMediaFrame) {
        guard owner === direct, connected, !reconnecting else { return }
        onVideo?(video, codec)
    }

    private func cancelAudioReader() {
        audioGeneration &+= 1
        audioReader?.cancel()
        audioReader = nil
    }

    private func startAudioReader() {
        guard let rx = direct, connected, audioEnabled, !reconnecting, audioReader == nil else { return }
        let generation = audioGeneration
        let sink = makeAudioSink?()
        // The Rust receiver has separate audio and video queues. Deliver PCM
        // directly to the sound engine even while AppKit is changing Spaces.
        audioReader = Task.detached(priority: .high) { [weak self] in
            var bytes = 0
            var last = ContinuousClock.now
            while !Task.isCancelled {
                let packet = rx.pollAudioFrame(timeoutMs: 8)
                if Task.isCancelled { return }
                if let packet {
                    if let sink {
                        sink(packet.data, packet.ptsMs)
                        bytes += packet.data.count
                    } else {
                        await self?.deliverAudio(packet, generation: generation)
                    }
                }
                if bytes > 0, last.duration(to: .now) >= .milliseconds(50) {
                    let count = bytes
                    bytes = 0
                    last = .now
                    Task { @MainActor [weak self] in
                        guard let self, self.audioGeneration == generation else { return }
                        self.onAudioBytes?(count)
                    }
                }
            }
        }
    }

    private func deliverAudio(_ packet: ReceivedMediaFrame, generation: UInt64) {
        guard generation == audioGeneration, connected, audioEnabled, !reconnecting else { return }
        onAudio?(packet)
    }

    private func clear() {
        cancelAudioReader()
        let notify = connected
        connected = false
        reconnecting = false
        session = nil
        audioEnabled = false
        mode = ""
        width = 0
        height = 0
        if notify {
            if settings.dynamicPin, endpoint != nil { rotatePin(); applySettings() }
            advertise()
            onClear?()
        }
    }

    public func stop() {
        closeAdmin()
        bootstrap?.stop()
        bootstrap = nil
        reader?.cancel()
        reader = nil
        diagnosticDecoder.stop()
        direct?.stop()
        direct = nil
        endpoint = nil
        temporaryPin = nil
        announcement.stop()
        clear()
    }

    isolated deinit { reader?.cancel(); audioReader?.cancel(); direct?.stop() }
}
