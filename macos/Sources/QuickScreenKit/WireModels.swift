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

public enum VirtualDisplayPreset: String, Sendable, Equatable, Codable, CaseIterable, Identifiable {
    case hd1080p60 = "1080p60"
    case uhd4K60 = "4k60"
    case uhd4KHiDPI = "4k_hidpi"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .hd1080p60: return "1080p @ 60fps（推荐低延迟）"
        case .uhd4K60: return "4K @ 60fps"
        case .uhd4KHiDPI: return "4K HiDPI（1080p Retina 锐利文字）"
        }
    }

    public var pixelWidth: Int {
        switch self {
        case .hd1080p60: return 1920
        case .uhd4K60, .uhd4KHiDPI: return 3840
        }
    }

    public var pixelHeight: Int {
        switch self {
        case .hd1080p60: return 1080
        case .uhd4K60, .uhd4KHiDPI: return 2160
        }
    }

    public var logicalWidth: Int {
        switch self {
        case .hd1080p60, .uhd4KHiDPI: return 1920
        case .uhd4K60: return 3840
        }
    }

    public var logicalHeight: Int {
        switch self {
        case .hd1080p60, .uhd4KHiDPI: return 1080
        case .uhd4K60: return 2160
        }
    }

    public var isHiDPI: Bool {
        self == .uhd4KHiDPI
    }

    public var refreshRateHz: Int { 60 }
}

public struct PhysicalDisplayInfo: Sendable, Equatable, Identifiable, Hashable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let isMain: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, isMain: Bool = false) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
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
    public var supportedCodecs: [VideoCodec]
    public var maxResolution: String
    public var requiresPin: Bool
    public var isBusy: Bool
    public var preemptionPolicy: PreemptionPolicy
    public var appVersion: String
    public var estimatedLatencyMs: Int?

    public init(
        id: String,
        roomName: String,
        organizationName: String = "",
        host: String,
        port: UInt16 = QuickScreenDefaults.controlPort,
        supportedCodecs: [VideoCodec] = [.h265, .h264],
        maxResolution: String = "3840x2160@60",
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
        self.supportedCodecs = supportedCodecs
        self.maxResolution = maxResolution
        self.requiresPin = requiresPin
        self.isBusy = isBusy
        self.preemptionPolicy = preemptionPolicy
        self.appVersion = appVersion
        self.estimatedLatencyMs = estimatedLatencyMs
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
            .compactMap { VideoCodec(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }
        let codecs = parsedCodecs.isEmpty ? [VideoCodec.h264] : parsedCodecs
        let maxRes = txtRecord["max_res"] ?? "1920x1080@60"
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
            supportedCodecs: codecs,
            maxResolution: maxRes,
            requiresPin: requiresPin,
            isBusy: isBusy,
            preemptionPolicy: preempt,
            appVersion: version
        )
    }

    public static func manual(from endpoint: ResolvedEndpoint, label: String? = nil) -> DiscoveredDevice {
        DiscoveredDevice(
            id: "manual-\(endpoint.host)-\(endpoint.port)",
            roomName: label ?? endpoint.host,
            organizationName: endpoint.source == .quickCode ? "快连码直连" : "IP 直连",
            host: endpoint.host,
            port: endpoint.port
        )
    }
}
