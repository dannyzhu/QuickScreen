import Foundation

public enum VideoCodec: String, Sendable, Equatable, Codable, CaseIterable {
    case h265
    case h264
}

public enum PreemptionPolicy: String, Sendable, Equatable, Codable {
    case lastWins = "last"
    case firstLocked = "lock"
}

public enum CastMode: String, Sendable, Equatable, Codable, CaseIterable {
    case mirror
    case extend
    case appWindow = "app_window"

    public var displayTitle: String {
        switch self {
        case .mirror: return "镜像屏幕"
        case .extend: return "作为扩展副屏"
        case .appWindow: return "共享应用窗口"
        }
    }
}

public enum MirrorAspectMode: String, Sendable, Equatable, Codable, CaseIterable {
    case keepNative = "keep_native"
    case fit16x9 = "fit_16x9"

    public var displayTitle: String {
        switch self {
        case .keepNative: return "保持原屏比例"
        case .fit16x9: return "适配电视 16:9"
        }
    }
}

public struct DeviceResolutionSpec: Sendable, Equatable, Hashable {
    public let width: Int
    public let height: Int
    public let refreshRateHz: Int

    public init(width: Int, height: Int, refreshRateHz: Int = 60) {
        if width <= 0 || height <= 0 {
            self.width = 1920
            self.height = 1080
        } else {
            self.width = max(width, height)
            self.height = min(width, height)
        }
        self.refreshRateHz = refreshRateHz > 0 ? refreshRateHz : 60
    }

    public static func parseStrict(_ raw: String) -> DeviceResolutionSpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let atParts = trimmed.split(separator: "@", maxSplits: 2, omittingEmptySubsequences: false)
        guard atParts.count == 1 || atParts.count == 2 else {
            return nil
        }

        let dimsRaw = String(atParts[0])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "×", with: "x")
            .lowercased()
        let dimParts = dimsRaw.split(separator: "x", maxSplits: 2, omittingEmptySubsequences: false)
        guard dimParts.count == 2,
              let parsedW = Int(dimParts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let parsedH = Int(dimParts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              parsedW > 0,
              parsedH > 0 else {
            return nil
        }

        var fps = 60
        if atParts.count == 2 {
            var fpsText = String(atParts[1])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if fpsText.hasSuffix("hz") {
                fpsText = String(fpsText.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if fpsText.hasSuffix("fps") {
                fpsText = String(fpsText.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let parsedFps = Int(fpsText), parsedFps > 0 {
                fps = parsedFps
            }
        }

        return DeviceResolutionSpec(width: parsedW, height: parsedH, refreshRateHz: fps)
    }

    public static func parse(_ raw: String) -> DeviceResolutionSpec {
        parseStrict(raw) ?? DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60)
    }

    public var tierBadge: String {
        if width >= 7680 && height >= 4320 { return "8K" }
        if width >= 6016 && height >= 3384 { return "6K" }
        if width >= 5120 && height >= 2880 { return "5K" }
        if width >= 3840 && height >= 2160 {
            return "4K"
        }
        if width >= 2560 && height >= 1440 {
            return "2K"
        }
        if width >= 1920 && height >= 1080 {
            return "1080p"
        }
        if width >= 1280 && height >= 720 {
            return "720p"
        }
        return "\(String(height))p"
    }

    public var dimensionsText: String {
        "\(String(width))×\(String(height))"
    }

    public var compactLabel: String {
        "\(tierBadge) · \(dimensionsText)"
    }

    public var supports4K: Bool {
        width >= 3840 && height >= 2160
    }
}

public enum MirrorResolutionPreset: String, Sendable, Equatable, Codable, CaseIterable, Identifiable {
    case hd1080p = "1080p"
    case uhd4K = "4k"
    case native

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .hd1080p: return "1080p 流畅"
        case .uhd4K: return "4K 超清"
        case .native: return "原生匹配"
        }
    }

    public var maxWidth: Int {
        switch self {
        case .hd1080p: return 1920
        case .uhd4K: return 3840
        case .native: return DisplayTarget.pixelLimit.width
        }
    }

    public var maxHeight: Int {
        switch self {
        case .hd1080p: return 1080
        case .uhd4K: return 2160
        case .native: return DisplayTarget.pixelLimit.height
        }
    }

    public func isSupported(by spec: DeviceResolutionSpec) -> Bool {
        if self == .native { return spec.width > 1920 || spec.height > 1080 }
        return maxWidth <= spec.width && maxHeight <= spec.height
    }

    public static func supportedPresets(for device: DiscoveredDevice?) -> [MirrorResolutionPreset] {
        guard let device else { return allCases }
        let supported = allCases.filter { $0.isSupported(by: device.screenSpec) }
        return supported.isEmpty ? [.hd1080p] : supported
    }

    public func clamped(to device: DiscoveredDevice?) -> MirrorResolutionPreset {
        let supported = Self.supportedPresets(for: device)
        return supported.contains(self) ? self : (supported.first ?? .hd1080p)
    }
}

public enum StreamQualityTier: String, Sendable, Equatable, Codable, CaseIterable, Identifiable {
    case smooth = "smooth"
    case high = "high"
    case ultra = "ultra"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .smooth: return "流畅"
        case .high: return "高清"
        case .ultra: return "超清原画"
        }
    }

    public var detailDescription: String {
        detailDescription(maxWidth: 3840, maxHeight: 2160)
    }

    public func detailDescription(maxWidth: Int, maxHeight: Int) -> String {
        let w = max(maxWidth, maxHeight)
        let h = min(maxWidth, maxHeight)
        if self != .smooth, w > 3840 || h > 2160 {
            let tier = DeviceResolutionSpec(width: w, height: h).tierBadge
            let mbps = Self.recommendedBitrateKbps(width: w, height: h, qualityTier: self) / 1000
            let label = self == .high ? "均衡高画质" : "原画高码率"
            let size = w <= 8192 && h > 0 && w * 9 == h * 16 ? tier : "\(maxWidth)×\(maxHeight)"
            return "\(label)（\(size) 约 \(mbps) Mbps）"
        }
        switch self {
        case .smooth:
            return "省流低延迟（适合信号一般的多人无线网络）"
        case .high:
            if w >= 3840 && h >= 2160 {
                return "均衡高画质（4K 约 36 Mbps，兼顾清晰度与流畅度）"
            } else if w >= 2560 && h >= 1440 {
                return "均衡高画质（2K 约 24 Mbps，兼顾清晰度与流畅度）"
            } else {
                return "均衡高画质（1080p 约 16 Mbps，兼顾清晰度与流畅度）"
            }
        case .ultra:
            if w >= 3840 && h >= 2160 {
                return "原画高码率（4K 约 52 Mbps，代码与细小文字极锐利）"
            } else if w >= 2560 && h >= 1440 {
                return "原画高码率（2K 约 35 Mbps，代码与细小文字极锐利）"
            } else {
                return "原画高码率（1080p 约 23 Mbps，代码与细小文字极锐利）"
            }
        }
    }

    public var bitrateMultiplier: Double {
        switch self {
        case .smooth: return 0.60
        case .high: return 1.00
        case .ultra: return 1.45
        }
    }

    public var encoderQuality: Float {
        switch self {
        case .smooth: return 0.68
        case .high: return 0.82
        case .ultra: return 0.92
        }
    }

    public static func recommendedBitrateKbps(
        width: Int,
        height: Int,
        codec: VideoCodec = .h265,
        qualityTier: StreamQualityTier = .high
    ) -> Int {
        let pixels = min(8192, max(0, width)) * min(8192, max(0, height))
        let base: Int
        if pixels >= 7680 * 4320 {
            base = (codec == .h265) ? 72_000 : 84_000
        } else if pixels >= 6016 * 3384 {
            base = (codec == .h265) ? 60_000 : 70_000
        } else if pixels >= 5120 * 2880 {
            base = (codec == .h265) ? 48_000 : 56_000
        } else if pixels >= 3840 * 2000 {
            base = (codec == .h265) ? 36_000 : 42_000
        } else if pixels >= 2560 * 1400 {
            base = (codec == .h265) ? 24_000 : 28_000
        } else {
            base = (codec == .h265) ? 16_000 : 20_000
        }
        return max(2_000, Int((Double(base) * qualityTier.bitrateMultiplier).rounded()))
    }
}

public enum VirtualDisplayPreset: Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case hd1080p60, uhd4KHiDPI, uhd4K2KHiDPI, uhd4K60
    // Resolved only for a live display. Persist user intent, never a peer's mode.
    case matched(DesktopFit)

    public static let allCases: [Self] = [.hd1080p60, .uhd4KHiDPI, .uhd4K2KHiDPI, .uhd4K60]

    public var rawValue: String {
        switch self {
        case .hd1080p60: "1080p60"
        case .uhd4KHiDPI: "4k_hidpi"
        case .uhd4K2KHiDPI: "4k_2k_hidpi"
        case .uhd4K60: "4k60"
        case .matched(let fit): "matched-\(fit.width)x\(fit.height)-\(fit.logicalWidth)x\(fit.logicalHeight)@\(fit.hz)"
        }
    }

    public init?(rawValue: String) {
        guard let preset = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = preset
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let preset = Self(rawValue: try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown display preset")
        }
        self = preset
    }

    public func encode(to encoder: Encoder) throws {
        if case .matched = self {
            throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath,
                debugDescription: "Live display modes cannot be stored as presets"))
        }
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .matched(let fit): return "自动匹配 · \(fit.width)×\(fit.height)"
        case .hd1080p60: return "1080p @ 60fps（极速低延迟）"
        case .uhd4KHiDPI: return "4K HiDPI · 1080p 视野（推荐 4K 电视 · Retina 超清）"
        case .uhd4K2KHiDPI: return "4K HiDPI · 2K 视野（大桌面 · Retina 清晰）"
        case .uhd4K60: return "4K 原生 1:1（3840×2160 · 界面较小）"
        }
    }

    public var pixelWidth: Int {
        switch self {
        case .matched(let fit): return fit.width
        case .hd1080p60: return 1920
        case .uhd4KHiDPI, .uhd4K2KHiDPI, .uhd4K60: return 3840
        }
    }

    public var pixelHeight: Int {
        switch self {
        case .matched(let fit): return fit.height
        case .hd1080p60: return 1080
        case .uhd4KHiDPI, .uhd4K2KHiDPI, .uhd4K60: return 2160
        }
    }

    public var logicalWidth: Int {
        switch self {
        case .matched(let fit): return fit.logicalWidth
        case .hd1080p60, .uhd4KHiDPI: return 1920
        case .uhd4K2KHiDPI: return 2560
        case .uhd4K60: return 3840
        }
    }

    public var logicalHeight: Int {
        switch self {
        case .matched(let fit): return fit.logicalHeight
        case .hd1080p60, .uhd4KHiDPI: return 1080
        case .uhd4K2KHiDPI: return 1440
        case .uhd4K60: return 2160
        }
    }

    public var backingPixelWidth: Int {
        switch self {
        case .matched(let fit): return fit.logicalWidth * (isHiDPI ? 2 : 1)
        case .hd1080p60: return 1920
        case .uhd4KHiDPI, .uhd4K60: return 3840
        case .uhd4K2KHiDPI: return 5120
        }
    }

    public var backingPixelHeight: Int {
        switch self {
        case .matched(let fit): return fit.logicalHeight * (isHiDPI ? 2 : 1)
        case .hd1080p60: return 1080
        case .uhd4KHiDPI, .uhd4K60: return 2160
        case .uhd4K2KHiDPI: return 2880
        }
    }

    public var isHiDPI: Bool {
        if case .matched(let fit) = self { return fit.width != fit.logicalWidth }
        return self == .uhd4KHiDPI || self == .uhd4K2KHiDPI
    }

    public var refreshRateHz: Int {
        if case .matched(let fit) = self { return fit.hz }
        return 60
    }

    public func isSupported(by spec: DeviceResolutionSpec) -> Bool {
        pixelWidth <= spec.width && pixelHeight <= spec.height
    }

    public static func supportedPresets(for device: DiscoveredDevice?) -> [VirtualDisplayPreset] {
        guard let device else { return allCases }
        let supported = allCases.filter { $0.isSupported(by: device.resolutionSpec) }
        return supported.isEmpty ? [.hd1080p60] : supported
    }

    public func clamped(to device: DiscoveredDevice?) -> VirtualDisplayPreset {
        let supported = Self.supportedPresets(for: device)
        return supported.contains(self) ? self : (supported.first ?? .hd1080p60)
    }
}

public struct PhysicalDisplayInfo: Sendable, Equatable, Identifiable, Hashable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isMain: Bool

    public init(
        id: UInt32,
        name: String,
        width: Int,
        height: Int,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        isMain: Bool = false
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth ?? width
        self.pixelHeight = pixelHeight ?? height
        self.isMain = isMain
    }
}

public struct ShareableWindowInfo: Sendable, Equatable, Identifiable, Hashable {
    public let id: UInt32
    public let title: String
    public let appName: String
    public let bundleIdentifier: String
    public let owningPID: Int32
    public let width: Int
    public let height: Int
    public let isOnScreen: Bool

    public init(
        id: UInt32,
        title: String,
        appName: String,
        bundleIdentifier: String,
        owningPID: Int32,
        width: Int,
        height: Int,
        isOnScreen: Bool = true
    ) {
        self.id = id
        self.title = title
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.owningPID = owningPID
        self.width = width
        self.height = height
        self.isOnScreen = isOnScreen
    }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }
}

public enum AudioCaptureScope: Sendable, Equatable, Hashable {
    case systemGlobal
    case application(pid: Int32)
}

public struct TelemetrySnapshot: Sendable, Equatable {
    public var rttMs: Double?
    public var fps: Double
    public var bitrateKbps: Int
    public var transport: String
    public var droppedVideoFrames: Int
    public var droppedAudioPackets: Int

    public init(
        rttMs: Double? = nil,
        fps: Double = 0,
        bitrateKbps: Int = 0,
        transport: String = "udp",
        droppedVideoFrames: Int = 0,
        droppedAudioPackets: Int = 0
    ) {
        self.rttMs = rttMs
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.transport = transport
        self.droppedVideoFrames = droppedVideoFrames
        self.droppedAudioPackets = droppedAudioPackets
    }

    public var formattedRttText: String {
        guard let rttMs else { return "待测" }
        return String(format: "%.1f ms", rttMs)
    }

    public var compactRttText: String {
        guard let rttMs else { return "待测" }
        return String(format: "%.0f ms", rttMs)
    }
}

public enum DiscoveryParseError: Error, Sendable, Equatable {
    case missingHost
    case invalidPort
}

public struct DiscoveredDevice: Sendable, Equatable, Identifiable, Hashable, Codable {
    public let id: String
    public var roomName: String
    public var organizationName: String
    public var host: String
    public var port: UInt16
    public var webPort: UInt16?
    public var supportedCodecs: [VideoCodec]
    public var displayPixels: String?
    public var displayHint: DisplayTarget? { displayPixels.flatMap(DisplayTarget.init(hint:)) }
    public var screenSpec: DeviceResolutionSpec {
        guard let fit = displayHint?.fit(cap: resolutionSpec) else { return resolutionSpec }
        return .init(width: fit.width, height: fit.height, refreshRateHz: fit.hz)
    }
    public var maxResolution: String
    public var codecCapabilities: String
    public var requiresPin: Bool
    public var isBusy: Bool
    public var preemptionPolicy: PreemptionPolicy
    public var appVersion: String
    public var estimatedLatencyMs: Int?

    private enum CodingKeys: String, CodingKey {
        case id
        case roomName
        case organizationName
        case host
        case port
        case webPort
        case supportedCodecs
        case maxResolution, displayPixels
        case codecCapabilities
        case requiresPin
        case isBusy
        case preemptionPolicy
        case appVersion
        case estimatedLatencyMs
    }

    public init(
        id: String,
        roomName: String,
        organizationName: String = "",
        host: String,
        port: UInt16 = QuickScreenDefaults.controlPort,
        webPort: UInt16? = nil,
        supportedCodecs: [VideoCodec] = [.h265, .h264],
        displayPixels: String? = nil,
        maxResolution: String = "3840x2160@60",
        codecCapabilities: String = "",
        requiresPin: Bool = false,
        isBusy: Bool = false,
        preemptionPolicy: PreemptionPolicy = .lastWins,
        appVersion: String = "1.0.0",
        estimatedLatencyMs: Int? = nil
    ) {
        self.id = id
        self.roomName = roomName
        self.organizationName = organizationName
        self.host = host
        self.port = port
        self.webPort = webPort
        self.supportedCodecs = supportedCodecs
        self.displayPixels = displayPixels
        self.maxResolution = maxResolution
        self.codecCapabilities = codecCapabilities
        self.requiresPin = requiresPin
        self.isBusy = isBusy
        self.preemptionPolicy = preemptionPolicy
        self.appVersion = appVersion
        self.estimatedLatencyMs = estimatedLatencyMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.roomName = try container.decode(String.self, forKey: .roomName)
        self.organizationName = try container.decodeIfPresent(String.self, forKey: .organizationName) ?? ""
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(UInt16.self, forKey: .port)
        self.webPort = try container.decodeIfPresent(UInt16.self, forKey: .webPort)
        self.supportedCodecs = try container.decodeIfPresent([VideoCodec].self, forKey: .supportedCodecs) ?? [.h265, .h264]
        self.displayPixels = try container.decodeIfPresent(String.self, forKey: .displayPixels)
        self.maxResolution = try container.decodeIfPresent(String.self, forKey: .maxResolution) ?? "1920x1080@60"
        self.codecCapabilities = try container.decodeIfPresent(String.self, forKey: .codecCapabilities) ?? ""
        self.requiresPin = try container.decodeIfPresent(Bool.self, forKey: .requiresPin) ?? false
        self.isBusy = try container.decodeIfPresent(Bool.self, forKey: .isBusy) ?? false
        self.preemptionPolicy = try container.decodeIfPresent(PreemptionPolicy.self, forKey: .preemptionPolicy) ?? .lastWins
        self.appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion) ?? "1.0.0"
        self.estimatedLatencyMs = try container.decodeIfPresent(Int.self, forKey: .estimatedLatencyMs)
    }

    public var parsedCodecCapabilities: [VideoCodec: DeviceResolutionSpec] {
        let trimmed = codecCapabilities.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        var result: [VideoCodec: DeviceResolutionSpec] = [:]
        for entry in trimmed.split(separator: ",") {
            let parts = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let codecKey = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let specRaw = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !specRaw.isEmpty else { continue }
            let codec: VideoCodec?
            switch codecKey {
            case "h265", "hevc":
                codec = .h265
            case "h264", "avc":
                codec = .h264
            default:
                codec = VideoCodec(rawValue: codecKey)
            }
            guard let resolvedCodec = codec,
                  let spec = DeviceResolutionSpec.parseStrict(specRaw) else {
                continue
            }
            result[resolvedCodec] = spec
        }
        return result
    }

    public var effectiveSupportedCodecs: [VideoCodec] {
        var declared: [VideoCodec] = []
        for codec in supportedCodecs where !declared.contains(codec) {
            declared.append(codec)
        }
        let caps = parsedCodecCapabilities
        if !caps.isEmpty {
            let intersected = declared.filter { caps[$0] != nil }
            if !intersected.isEmpty {
                return intersected
            }
            let fromCaps = [VideoCodec.h265, .h264].filter { caps[$0] != nil }
            if !fromCaps.isEmpty {
                return fromCaps
            }
        }
        return declared.isEmpty ? [.h264] : declared
    }

    public func resolutionSpecIfSupported(for codec: VideoCodec) -> DeviceResolutionSpec? {
        let supported = effectiveSupportedCodecs
        guard supported.contains(codec) else {
            return nil
        }
        let caps = parsedCodecCapabilities
        if !caps.isEmpty {
            return caps[codec]
        }
        return DeviceResolutionSpec.parse(maxResolution)
    }

    public func resolutionSpec(for codec: VideoCodec) -> DeviceResolutionSpec {
        if let cap = resolutionSpecIfSupported(for: codec) {
            return cap
        }
        if let cap = parsedCodecCapabilities[codec] {
            return cap
        }
        return DeviceResolutionSpec.parse(maxResolution)
    }

    public func preferredCodecs(forWidth width: Int, height: Int, hardwareHEVC: Bool = true) -> [VideoCodec] {
        let reqW = max(width, height)
        let reqH = min(width, height)
        let supported = effectiveSupportedCodecs
        let order: [VideoCodec] = hardwareHEVC ? [.h265, .h264] : [.h264, .h265]
        let canonicalOrder = order.filter { supported.contains($0) }
        let candidates = canonicalOrder.isEmpty ? supported : canonicalOrder
        let supporting = candidates.filter { codec in
            guard let spec = resolutionSpecIfSupported(for: codec) else { return false }
            return spec.width >= reqW && spec.height >= reqH
        }
        let others = candidates.filter { !supporting.contains($0) }
        return supporting + others
    }

    public var resolutionSpec: DeviceResolutionSpec {
        let supported = effectiveSupportedCodecs
        let caps = parsedCodecCapabilities
        let validCaps = supported.compactMap { caps[$0] }
        if let best = validCaps.max(by: { lhs, rhs in
            let lhsArea = lhs.width * lhs.height
            let rhsArea = rhs.width * rhs.height
            if lhsArea != rhsArea {
                return lhsArea < rhsArea
            }
            if lhs.refreshRateHz != rhs.refreshRateHz {
                return lhs.refreshRateHz < rhs.refreshRateHz
            }
            return lhs.width < rhs.width
        }) {
            return best
        }
        return DeviceResolutionSpec.parse(maxResolution)
    }

    public var quickConnectCode: String? {
        try? QuickConnectResolver.encode(host: host, port: port)
    }

    public static func fromBonjour(
        instanceName: String,
        host: String,
        port: UInt16,
        txtRecord: [String: String]
    ) throws -> DiscoveredDevice {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw DiscoveryParseError.missingHost
        }
        guard port > 0 else {
            throw DiscoveryParseError.invalidPort
        }

        let deviceID = txtRecord["id"]?.isEmpty == false ? txtRecord["id"]! : "bonjour-\(trimmedHost):\(port)"
        let roomName = txtRecord["room"]?.isEmpty == false ? txtRecord["room"]! : instanceName
        let org = txtRecord["org"] ?? ""
        let codecsRaw = txtRecord["codecs"] ?? "h265,h264"
        let parsedCodecs = codecsRaw
            .split(separator: ",")
            .compactMap { raw -> VideoCodec? in
                let normalized = raw.trimmingCharacters(in: .whitespaces).lowercased()
                switch normalized {
                case "h265", "hevc":
                    return .h265
                case "h264", "avc":
                    return .h264
                default:
                    return VideoCodec(rawValue: normalized)
                }
            }
        let codecs = parsedCodecs.isEmpty ? [VideoCodec.h264] : parsedCodecs
        let maxRes = txtRecord["max_res"] ?? "1920x1080@60"
        let codecCaps = txtRecord["codec_caps"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requiresPin = txtRecord["pin"] == "1" || txtRecord["pin"]?.lowercased() == "true"
        let isBusy = txtRecord["busy"] == "1" || txtRecord["busy"]?.lowercased() == "true"
        let preempt: PreemptionPolicy = (txtRecord["preempt"] == "lock" || txtRecord["preempt"] == "first_locked")
            ? .firstLocked
            : .lastWins
        let version = txtRecord["ver"] ?? "1.0.0"

        return DiscoveredDevice(
            id: deviceID,
            roomName: roomName,
            organizationName: org,
            host: trimmedHost,
            port: port,
            webPort: txtRecord["web_port"].flatMap(UInt16.init),
            supportedCodecs: codecs,
            displayPixels: txtRecord["display_px"],
            maxResolution: maxRes,
            codecCapabilities: codecCaps,
            requiresPin: requiresPin,
            isBusy: isBusy,
            preemptionPolicy: preempt,
            appVersion: version
        )
    }

    public static func manual(
        from endpoint: ResolvedEndpoint,
        label: String? = nil,
        maxResolution: String = "1920x1080@60"
    ) -> DiscoveredDevice {
        DiscoveredDevice(
            id: "manual-\(endpoint.host)-\(endpoint.port)",
            roomName: label ?? endpoint.host,
            organizationName: endpoint.source == .quickCode ? "快连码直连" : "IP 直连",
            host: endpoint.host,
            port: endpoint.port,
            maxResolution: maxResolution
        )
    }
}
