import AVFoundation
import VideoToolbox
import Foundation

@MainActor
public final class ReceiverPlayer {
    public let player = AVPlayer()
    var mediaMetrics = ReceiverMediaMetrics()
    public var onStart: (() -> Void)?
    public var canStart: (() -> Bool)?
    public var isActive: Bool { player.currentItem != nil }

    private let allowLoopback: Bool
    private let preferences: UserDefaults?
    private static let languageKey = "receiver.subtitle.language"
    private static let scaleKey = "receiver.subtitle.scale"
    private static let backgroundKey = "receiver.subtitle.background"
    private static let fontKey = "receiver.subtitle.font"
    private static let bottomKey = "receiver.subtitle.bottomDp"
    private static let effectKey = "receiver.subtitle.effect"

    public enum SubtitleFont: String, CaseIterable, Sendable {
        case automatic = "自动", sansSerif = "无衬线", serif = "衬线", monospace = "等宽"

        fileprivate var family: CFString {
            switch self {
            case .automatic: kCMTextMarkupGenericFontName_Default
            case .sansSerif: kCMTextMarkupGenericFontName_SansSerif
            case .serif: kCMTextMarkupGenericFontName_Serif
            case .monospace: kCMTextMarkupGenericFontName_Monospace
            }
        }
    }

    public enum SubtitleEffect: String, CaseIterable, Sendable {
        case `default` = "默认", outline = "描边", shadow = "阴影", raised = "浮雕", depressed = "凹陷"

        fileprivate var edge: CFString {
            switch self {
            case .default: kCMTextMarkupCharacterEdgeStyle_None
            case .outline: kCMTextMarkupCharacterEdgeStyle_Uniform
            case .shadow: kCMTextMarkupCharacterEdgeStyle_DropShadow
            case .raised: kCMTextMarkupCharacterEdgeStyle_Raised
            case .depressed: kCMTextMarkupCharacterEdgeStyle_Depressed
            }
        }
    }

    public var subtitleFont: SubtitleFont = .automatic {
        didSet {
            preferences?.set(subtitleFont.rawValue, forKey: Self.fontKey)
            applySubtitleStyle()
        }
    }
    public var subtitleEffect: SubtitleEffect = .default {
        didSet {
            preferences?.set(subtitleEffect.rawValue, forKey: Self.effectKey)
            applySubtitleStyle()
        }
    }
    weak var captionOverlay: ReceiverCaptions?
    public var subtitleBottomDp = 3 {
        didSet {
            guard (0...100).contains(subtitleBottomDp) else { subtitleBottomDp = oldValue; return }
            preferences?.set(subtitleBottomDp, forKey: Self.bottomKey)
            captionOverlay?.redraw()
        }
    }

    public static let subtitleScales = [0.75, 1, 1.25, 1.5]
    public var subtitleScale: Double = 1 {
        didSet {
            guard Self.subtitleScales.contains(subtitleScale) else { subtitleScale = oldValue; return }
            preferences?.set(subtitleScale, forKey: Self.scaleKey)
            applySubtitleStyle()
        }
    }
    public var subtitleBackground = true {
        didSet {
            preferences?.set(subtitleBackground, forKey: Self.backgroundKey)
            applySubtitleStyle()
        }
    }
    public private(set) var subtitleLanguage = "off" {
        didSet { preferences?.set(subtitleLanguage, forKey: Self.languageKey) }
    }

    public init(allowLoopback: Bool = false, preferences: UserDefaults? = nil) {
        self.allowLoopback = allowLoopback
        self.preferences = preferences ?? (allowLoopback ? nil : UserDefaults.standard)
        if let dp = self.preferences?.object(forKey: Self.bottomKey) as? Int, (0...100).contains(dp) {
            subtitleBottomDp = dp
        }
        if let scale = self.preferences?.double(forKey: Self.scaleKey), Self.subtitleScales.contains(scale) {
            subtitleScale = scale
        }
        subtitleFont = self.preferences?.string(forKey: Self.fontKey).flatMap(SubtitleFont.init(rawValue:)) ?? .automatic
        subtitleEffect = self.preferences?.string(forKey: Self.effectKey).flatMap(SubtitleEffect.init(rawValue:)) ?? .default
        subtitleBackground = self.preferences?.object(forKey: Self.backgroundKey) as? Bool ?? true
        if let tag = self.preferences?.string(forKey: Self.languageKey), tag.range(of: "^[a-zA-Z0-9-]{1,63}$", options: .regularExpression) != nil {
            subtitleLanguage = tag
        }
    }

    func accepts(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty,
              !host.hasSuffix("."), host != "localhost", !host.hasSuffix(".localhost"),
              !host.hasSuffix(".local"), !host.hasSuffix(".internal"),
              (1...65535).contains(url.port ?? 80) else { return false }
        var addr = in_addr()
        if inet_aton(host, &addr) == 1 {
            let ip = UInt32(bigEndian: addr.s_addr)
            let first = ip >> 24
            if first == 127 { return allowLoopback && host == "127.0.0.1" }
            return first > 0 && first < 224 && ip >> 16 != 0xa9fe && host == String(cString: inet_ntoa(addr))
        }
        // The renderer currently advertises IPv4 only. Fail closed for IPv6
        // literals (including v4-mapped and scoped link-local addresses).
        return host.contains(".") && host.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
        }
    }

    public var onEnd: (() -> Void)?
    public var onChange: (() -> Void)?
    /// Readiness here is the player's buffering state. Video rendering is
    /// separately signalled by AVPlayerLayer.isReadyForDisplay.
    public var isReady: Bool { player.currentItem?.status == .readyToPlay }
    public var isBuffering: Bool {
        isPlaying && (recoveryPosition != nil || !isReady || player.timeControlStatus != .playing)
    }
    public var isPlaying: Bool { isActive && (isFCUP ? wantsPlayback : player.rate != 0) }
    public var volume: Float {
        get { player.volume }
        set { player.volume = max(0, min(newValue, 1)); changed() }
    }
    public var muted: Bool {
        get { player.isMuted }
        set { player.isMuted = newValue; changed() }
    }
    private var speed: Float = 1
    public var rate: Float {
        get { speed }
        set {
            guard [1, 1.25, 1.5, 1.75, 2].contains(newValue) else { return }
            speed = newValue
            if isPlaying { player.rate = speed }
            changed()
        }
    }
    public var position: Double { seconds(player.currentTime()) }
    /// Preserve the sender's requested starting point while FCUP loads.
    public var reportPosition: Double { isFCUP ? (pendingSeek ?? recoveryPosition ?? position) : position }
    public var duration: Double { seconds(player.currentItem?.duration ?? .zero) }
    private func seconds(_ time: CMTime) -> Double { time.seconds.isFinite ? max(0, time.seconds) : 0 }
    private func changed() { onChange?() }

    // AirPlay distinguishes transport waiting from an explicit pause. Preserve
    // the controller's intent even when AVPlayer temporarily reports rate zero.
    var onPauseIndicator: ((Bool) -> Void)?
    var pausedByUser: Bool { isActive && !wantsPlayback }
    private var wantsPlayback = false {
        didSet { onPauseIndicator?(pausedByUser) }
    }
    private var stalledTicks = 0
    private var lastPosition: Double?

    public var bufferedSeconds: Double {
        let now = position
        return player.currentItem?.loadedTimeRanges.compactMap { value -> Double? in
            let range = value.timeRangeValue
            guard range.start.seconds <= now + 0.05, range.end.seconds.isFinite else { return nil }
            return max(0, range.end.seconds - now)
        }.max() ?? 0
    }

    private func monitorAirPlay() {
        guard isFCUP, wantsPlayback, isReady, pendingSeek == nil, recoveryPosition == nil,
              let item = player.currentItem else { return }
        let now = position
        defer { lastPosition = now }
        guard let previous = lastPosition, abs(previous - now) < 0.02,
              duration == 0 || now < duration - 0.2 else {
            stalledTicks = 0
            return
        }
        stalledTicks += 1
        // Let ABR recover on its own while starved. Only restart with a
        // contiguous playable buffer and back off between attempts.
        guard stalledTicks >= 3, (stalledTicks - 3) % 12 == 0,
              !item.isPlaybackBufferEmpty,
              bufferedSeconds >= 2 * Double(speed) || item.isPlaybackLikelyToKeepUp else { return }
        player.playImmediately(atRate: speed)
    }

    private var observation: Observation?
    private(set) var recoveryCount = 0
    private var recoveryPosition: Double?

    // A not-yet-loaded FCUP rendition can return 503. Let AVPlayer recover
    // on its own first. Only terminal item failures reopen the helper master,
    // which now omits failed renditions. Never retry a normal end or DLNA URL.
    private func recover(_ observation: Observation) {
        guard observation.retry == nil else { return }
        let delays = [250, 900]
        guard let url = helperMaster, recoveryCount < delays.count else { stop(); return }
        let delay = delays[recoveryCount]
        recoveryCount += 1
        recoveryPosition = reportPosition
        earlySeekID = nil
        observation.retry = Task { @MainActor [weak self, weak observation] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard let self, let observation, self.observation === observation else { return }
            guard self.canStart?() != false else { self.stop(); return }
            // Never keep the manual checkmark after a fixed rendition fails.
            if self.hasFixedRendition { self.selectedHeight = nil }
            let cap = self.selectedHeight.flatMap { self.resolutions[$0] } ?? .zero
            self.replacePlaylist(url, cap: cap)
        }
        changed()
    }

    // Reuse the player and its rendering surface. Replacing only the item
    // discards already buffered lower-resolution fragments without ending AirPlay.
    private func replacePlaylist(_ url: URL, cap: CGSize) {
        let position = reportPosition
        let playing = wantsPlayback
        recoveryPosition = nil
        pendingSeek = nil
        earlySeekID = nil
        stalledTicks = 0
        lastPosition = nil
        options?.cancel()
        subtitles = nil
        selectedSubtitle = nil
        install(url, helper: true, cap: cap)
        if position > 0 { seek(position) }
        if playing { resume() } else { pause() }
    }

    private final class Observation: @unchecked Sendable {
        var tokens = [NSObjectProtocol]()
        var status: NSKeyValueObservation?
        var duration: NSKeyValueObservation?
        var timeControl: NSKeyValueObservation?
        var heartbeat: Task<Void, Never>?
        var retry: Task<Void, Never>?
        var startup: Task<Void, Never>?
        deinit {
            startup?.cancel()
            retry?.cancel()
            heartbeat?.cancel()
            for token in tokens { NotificationCenter.default.removeObserver(token) }
        }
    }

    private func observe(_ item: AVPlayerItem) {
        let observation = Observation()
        self.observation = observation
        if #available(macOS 15, *), mediaMetrics.hls {
            observation.startup = mediaMetrics.startup.monitor(item, helper: isFCUP)
        }
        observation.heartbeat = Task { @MainActor [weak self, weak observation] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, let observation, self.observation === observation else { return }
                self.monitorAirPlay()
                self.changed()
            }
        }
        let ended: @Sendable (Bool) -> Void = { [weak self, weak observation] failed in
            Task { @MainActor in
                guard let observation, self?.observation === observation else { return }
                if failed { self?.recover(observation) } else { self?.stop() }
            }
        }
        for name in [Notification.Name.AVPlayerItemDidPlayToEndTime, .AVPlayerItemFailedToPlayToEndTime] {
            observation.tokens.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { note in
                ended(note.name == .AVPlayerItemFailedToPlayToEndTime)
            })
        }
        let ready: @Sendable () -> Void = { [weak self, weak observation] in
            Task { @MainActor in
                guard let observation, self?.observation === observation else { return }
                self?.applySeekIfReady()
                self?.changed()
            }
        }
        observation.status = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .failed { ended(true) }
            if item.status == .readyToPlay { ready() }
        }
        observation.timeControl = player.observe(\.timeControlStatus, options: [.new]) { _, _ in ready() }
        observation.duration = item.observe(\.duration, options: [.new]) { _, _ in ready() }
    }

    public func play(_ url: URL) { play(url, installed: { _ in }) }

    /// FCUP rehosts the master on this helper's current loopback port. Its
    /// segments can use other origins. Do not grant this exception to DLNA.
    @discardableResult
    public func playAirPlayPlaylist(_ url: URL, port: UInt16) -> Bool {
        guard port > 0, url.absoluteString == "http://localhost:\(port)/master.m3u8",
              canStart?() != false else { return false }
        open(url, helper: true, installed: { _ in })
        return isActive
    }

    func play(_ url: URL, installed: (AVPlayerItem) -> Void) {
        guard accepts(url), canStart?() != false else { return }
        open(url, helper: false, installed: installed)
    }

    private func open(_ url: URL, helper: Bool, installed: (AVPlayerItem) -> Void) {
        stop()
        mediaMetrics = ReceiverMediaMetrics(hls: helper || url.pathExtension.lowercased() == "m3u8")
        helperMaster = helper ? url : nil
        let item = install(url, helper: helper)
        installed(item)
        onStart?()
        resume()
    }

    @discardableResult
    private func install(_ url: URL, helper: Bool, cap: CGSize = .zero) -> AVPlayerItem {
        var restrictions: AVAssetReferenceRestrictions = [.forbidRemoteReferenceToLocal, .forbidLocalReferenceToRemote]
        if !helper { restrictions.insert(.forbidCrossSiteReference) }
        // YouTube can expose its UHD renditions only as VP9. Register before
        // AVFoundation evaluates the master, including after the first cast.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: restrictions.rawValue])
        let item = AVPlayerItem(asset: asset)
        if helper {
            // The helper puts the compatible HD rendition first, keeping
            // higher and lower variants available to AVPlayer from frame one.
            item.startsOnFirstEligibleVariant = recoveryCount == 0
            item.preferredMaximumResolution = cap
            // AVPlayer otherwise queued 90+ seconds of low-resolution media
            // on a real FCUP cast before a higher variant reached the screen.
            item.preferredForwardBufferDuration = 12
        }
        observe(item)
        loadOptions(item)
        item.textStyleRules = subtitleRules
        captionOverlay?.attach(item)
        player.replaceCurrentItem(with: item)
        return item
    }

    public func stop() {
        guard isActive else { return }
        observation = nil
        recoveryCount = 0
        recoveryPosition = nil
        mediaMetrics = ReceiverMediaMetrics()
        wantsPlayback = false
        lastPosition = nil
        stalledTicks = 0
        helperMaster = nil
        earlySeekID = nil
        pendingSeek = nil
        options?.cancel()
        options = nil
        subtitles = nil
        resolutions.removeAll()
        selectedHeight = nil
        selectedSubtitle = nil
        player.pause()
        captionOverlay?.attach(nil)
        player.replaceCurrentItem(with: nil)
        speed = 1
        onEnd?()
        changed()
    }
    public func pause() {
        wantsPlayback = false
        lastPosition = nil
        stalledTicks = 0
        player.pause()
        changed()
    }
    public func resume() {
        guard isActive else { return }
        wantsPlayback = true
        player.rate = rate
        changed()
    }
    private var helperMaster: URL?
    var isFCUP: Bool { helperMaster != nil }
    private var hasFixedRendition: Bool { isFCUP && selectedHeight != nil && resolutions.count > 1 }
    private var pendingSeek: Double?
    private var earlySeekID: UUID?

    public func seek(_ seconds: Double) {
        guard isActive, seconds.isFinite else { return }
        stalledTicks = 0
        lastPosition = nil
        pendingSeek = max(0, seconds)
        earlySeekID = nil
        if recoveryPosition != nil { changed(); return }
        guard isFCUP && !isReady && seconds >= 0 && seconds < 86_400 * 30 else {
            applySeekIfReady()
            return
        }

        // Let AVPlayer start fetching near the requested fragment instead of
        // first buffering the beginning of a VOD. Retry after readiness only
        // if AVFoundation could not honor the early request.
        let token = UUID()
        earlySeekID = token
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 2)) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.earlySeekID == token else { return }
                self.earlySeekID = nil
                if finished { self.pendingSeek = nil }
                else { self.applySeekIfReady() }
                self.changed()
            }
        }
        changed()
    }

    private func applySeekIfReady() {
        guard recoveryPosition == nil, earlySeekID == nil, let seconds = pendingSeek, duration > 0, isReady else { return }
        pendingSeek = nil
        player.seek(to: CMTime(seconds: min(duration, max(0, seconds)), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private var subtitles: AVMediaSelectionGroup?
    private var resolutions: [Int: CGSize] = [:]
    private var options: Task<Void, Never>?
    public private(set) var selectedSubtitle: Int? {
        didSet { if selectedSubtitle != oldValue { captionOverlay?.clear() } }
    }
    public private(set) var selectedHeight: Int?
    public var heights: [Int] { resolutions.keys.sorted(by: >) }
    public var subtitleNames: [String] { subtitles?.options.map(\.displayName) ?? [] }

    private func loadOptions(_ item: AVPlayerItem) {
        options = Task { [weak self] in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            let variants = try? await (item.asset as? AVURLAsset)?.load(.variants)
            guard let self, !Task.isCancelled, player.currentItem === item else { return }
            subtitles = group
            applySubtitlePreference()
            // A filtered master only advertises one resolution. Keep the full
            // choices and source diagnostics for subsequent switches.
            guard !hasFixedRendition else { changed(); return }
            resolutions.removeAll()
            mediaMetrics.setVariants(variants ?? [])
            for variant in variants ?? [] {
                guard let size = variant.videoAttributes?.presentationSize,
                      size.width > 0, size.height > 0, size.height < 65536 else { continue }
                resolutions[Int(size.height)] = size
            }
            changed()
        }
    }
    private var subtitleRules: [AVTextStyleRule] {
        let attributes: [String: Any] = [
            kCMTextMarkupAttribute_GenericFontFamilyName as String: subtitleFont.family,
            kCMTextMarkupAttribute_CharacterEdgeStyle as String: subtitleEffect.edge,
            kCMTextMarkupAttribute_RelativeFontSize as String: subtitleScale * 100,
            kCMTextMarkupAttribute_BackgroundColorARGB as String: [0.0, 0, 0, 0],
            kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String: [subtitleBackground ? 0.68 : 0, 0, 0, 0]
        ]
        guard let rule = AVTextStyleRule(textMarkupAttributes: attributes) else { return [] }
        return [rule]
    }

    private func applySubtitleStyle() {
        player.currentItem?.textStyleRules = subtitleRules
        captionOverlay?.redraw()
        changed()
    }

    // As on Android TV, persist only a language and style, never a track name,
    // URL or playlist index. An unavailable language does not erase the choice.
    private static func tag(_ option: AVMediaSelectionOption) -> String? {
        guard let name = option.extendedLanguageTag ?? option.locale?.identifier else { return nil }
        let language = Locale.Components(identifier: name).languageComponents
        guard let code = language.languageCode?.identifier, code != "und", (2...3).contains(code.count) else { return nil }
        return [code, language.script?.identifier, language.region?.identifier].compactMap { $0 }.joined(separator: "-")
    }

    private static func script(_ language: Locale.Language.Components) -> String? {
        if let script = language.script?.identifier { return script }
        guard language.languageCode?.identifier == "zh" else { return nil }
        switch language.region?.identifier {
        case "CN", "SG": return "Hans"
        case "TW", "HK", "MO": return "Hant"
        default: return nil
        }
    }

    private func applySubtitlePreference() {
        guard let group = subtitles, let item = player.currentItem else { return }
        let auto = subtitleLanguage == "auto"
        let target = auto ? (Locale.preferredLanguages.first ?? "") : subtitleLanguage
        let wanted = Locale.Components(identifier: target).languageComponents
        var best = 0
        var choice: AVMediaSelectionOption?
        if target != "off" {
            for track in group.options {
                guard let tag = Self.tag(track) else { continue }
                let other = Locale.Components(identifier: tag).languageComponents
                guard wanted.languageCode == other.languageCode else { continue }
                let a = Self.script(wanted), b = Self.script(other)
                let score = wanted == other ? 3 : a == b ? 2 : a == nil || b == nil ? 1 : 0
                if score > best { best = score; choice = track }
            }
        }
        if auto && choice == nil { choice = group.defaultOption ?? group.options.first }
        item.select(choice, in: group)
        selectedSubtitle = choice.flatMap { group.options.firstIndex(of: $0) }
    }

    public func selectAutomaticSubtitle() {
        subtitleLanguage = "auto"
        applySubtitlePreference()
        changed()
    }

    public func selectSubtitle(_ index: Int?) {
        guard let subtitles, let item = player.currentItem else { return }
        if let index, !subtitles.options.indices.contains(index) { return }
        let option = index.map { subtitles.options[$0] }
        subtitleLanguage = option.flatMap { Self.tag($0) } ?? "off"
        item.select(option, in: subtitles)
        selectedSubtitle = index
        changed()
    }
    public func selectHeight(_ height: Int?) {
        guard let item = player.currentItem, height != selectedHeight else { return }
        if let height, resolutions[height] == nil { return }
        let cap = height.flatMap { resolutions[$0] } ?? .zero
        selectedHeight = height
        if let master = helperMaster, resolutions.count > 1 {
            // Only our validated local FCUP helper understands this parameter.
            // Never append it to an external or signed media URL.
            recoveryCount = 0
            let url = height.map { master.appending(queryItems: [URLQueryItem(name: "height", value: String($0))]) } ?? master
            replacePlaylist(url, cap: cap)
        } else {
            item.preferredMaximumResolution = cap
            changed()
        }
    }
}

private final class MediaPreflight: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func reachableHost(_ name: String, peer: String?) -> Bool {
        if name == peer { return true }
        // Allow an explicit LAN literal for AirPlay. For DLNA a local server
        // must be the controller itself. Reject public DNS aliases to LAN IPs.
        var literal = in_addr()
        if peer == nil && inet_pton(AF_INET, name, &literal) == 1 { return true }
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, nil, &result) == 0, let head = result else { return false }
        defer { freeaddrinfo(head) }
        var cursor = result
        while let entry = cursor?.pointee {
            defer { cursor = entry.ai_next }
            guard let address = entry.ai_addr else { return false }
            if entry.ai_family == AF_INET {
                let addr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let ip = UInt32(bigEndian: addr.s_addr)
                let a = ip >> 24, b = (ip >> 16) & 255
                if a == 0 || a == 10 || a == 127 || a >= 224 || (a == 169 && b == 254) ||
                    (a == 100 && (64...127).contains(b)) || (a == 172 && (16...31).contains(b)) ||
                    (a == 192 && b == 168) { return false }
            } else if entry.ai_family == AF_INET6 {
                let first = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    $0.pointee.sin6_addr.__u6_addr.__u6_addr8.0
                }
                if first & 0xe0 != 0x20 { return false }
            } else { return false }
        }
        return true
    }
}

extension ReceiverPlayer {
    /// Validate untrusted network commands before replacing any active session.
    /// Only same-origin redirects are accepted. No cookies or credentials.
    public func validatedURL(_ source: URL, peer: String? = nil) async -> URL? {
        guard accepts(source), let host = source.host else { return nil }
        let resolver = Task.detached { MediaPreflight.reachableHost(host, peer: peer) }
        guard await resolver.value, !Task.isCancelled else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 3
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: MediaPreflight(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var url = source
        for _ in 0..<3 {
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { return nil }
            if (200...299).contains(http.statusCode) || [405,501].contains(http.statusCode) { return url }
            guard (300...399).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: url)?.absoluteURL,
                  accepts(next), next.host == host, next.port == source.port, next.scheme == source.scheme else { return nil }
            url = next
        }
        return nil
    }
}
