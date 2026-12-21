import Foundation
import Observation

public struct BootstrapProbeMetadata: Sendable, Equatable, Decodable {
    public private(set) var auth_required: Bool?
    public private(set) var control_port: UInt16?

    /// Desktop bootstrap-only listeners intentionally omit the TV admin capability.
    public func managementURL(for device: DiscoveredDevice) -> URL? {
        guard let port = device.webPort, port > 0, web_port == port,
              device.id == device_id, auth_required != nil, diagnostics_only != true,
              control_port == nil || control_port == device.port,
              let (a, b, _, _) = QuickConnectResolver.parseIPv4Octets(device.host),
              a == 10 || a == 192 && b == 168 || a == 172 && (16...31).contains(b)
        else { return nil }
        return URL(string: "http://\(device.host):\(port)/")
    }

    public let web_port: UInt16?
    public let diagnostics_only: Bool?
    public let device_id: String?
    public let room_name: String?
    public let display_px: String?
    public let max_res: String?
    public let codec_caps: String?
    public let supported_codecs: [String]?
    public let max_wallpaper_width: Int?
    public let max_wallpaper_height: Int?
    public let cast_state: String?
    public let app_version: String?

    public init(
        web_port: UInt16? = nil,
        diagnostics_only: Bool? = nil,
        device_id: String? = nil,
        room_name: String? = nil,
        display_px: String? = nil,
        max_res: String? = nil,
        codec_caps: String? = nil,
        supported_codecs: [String]? = nil,
        max_wallpaper_width: Int? = nil,
        max_wallpaper_height: Int? = nil,
        cast_state: String? = nil,
        app_version: String? = nil
    ) {
        self.web_port = web_port
        self.diagnostics_only = diagnostics_only
        self.device_id = device_id
        self.room_name = room_name
        self.display_px = display_px
        self.max_res = max_res
        self.codec_caps = codec_caps
        self.supported_codecs = supported_codecs
        self.max_wallpaper_width = max_wallpaper_width
        self.max_wallpaper_height = max_wallpaper_height
        self.cast_state = cast_state
        self.app_version = app_version
    }

    public static func resolveProbedDevice(
        from parsed: BootstrapProbeMetadata,
        endpoint: ResolvedEndpoint
    ) -> DiscoveredDevice {
        let trimmedID = parsed.device_id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedRoom = parsed.room_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedMaxRes = parsed.max_res?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedCodecCaps = parsed.codec_caps?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let maxRes: String
        if !trimmedMaxRes.isEmpty {
            let spec = DeviceResolutionSpec.parse(trimmedMaxRes)
            maxRes = "\(spec.width)x\(spec.height)@\(spec.refreshRateHz)"
        } else {
            // Never derive video decode capability from wallpaper dimensions.
            maxRes = "1920x1080@60"
        }

        var parsedCodecs: [VideoCodec] = []
        if let rawCodecs = parsed.supported_codecs {
            for raw in rawCodecs {
                let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let codec: VideoCodec?
                switch normalized {
                case "h265", "hevc":
                    codec = .h265
                case "h264", "avc":
                    codec = .h264
                default:
                    codec = VideoCodec(rawValue: normalized)
                }
                if let codec, !parsedCodecs.contains(codec) {
                    parsedCodecs.append(codec)
                }
            }
        }

        let probeDevice = DiscoveredDevice(
            id: trimmedID.isEmpty ? "manual-\(endpoint.host)-\(endpoint.port)" : trimmedID,
            roomName: trimmedRoom.isEmpty ? endpoint.host : trimmedRoom,
            organizationName: endpoint.source == .quickCode ? "快连码直连" : "IP 直连",
            host: endpoint.host,
            port: endpoint.port,
            webPort: parsed.web_port,
            supportedCodecs: parsedCodecs.isEmpty ? [.h265, .h264] : parsedCodecs,
            displayPixels: parsed.display_px,
            maxResolution: parsed.diagnostics_only == true ? "未提供播放" : maxRes,
            codecCapabilities: trimmedCodecCaps,
            isBusy: parsed.cast_state?.uppercased() == "BUSY"
        )
        if parsedCodecs.isEmpty && !probeDevice.parsedCodecCapabilities.isEmpty {
            return DiscoveredDevice(
                id: probeDevice.id,
                roomName: probeDevice.roomName,
                organizationName: probeDevice.organizationName,
                host: probeDevice.host,
                port: probeDevice.port,
                webPort: probeDevice.webPort,
                supportedCodecs: probeDevice.effectiveSupportedCodecs,
                displayPixels: parsed.display_px,
                maxResolution: probeDevice.maxResolution,
                codecCapabilities: probeDevice.codecCapabilities
            )
        }
        return probeDevice
    }

    public static func resolveProbedFavoriteDevice(
        from parsed: BootstrapProbeMetadata,
        record: FavoriteDeviceRecord
    ) -> DiscoveredDevice {
        let endpoint = ResolvedEndpoint(host: record.host, port: record.port, source: .directAddress)
        let base = resolveProbedDevice(from: parsed, endpoint: endpoint)
        let trimmedID = parsed.device_id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedRoom = parsed.room_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedCastState = parsed.cast_state?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAppVersion = parsed.app_version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let resolvedID = trimmedID.isEmpty ? record.id : trimmedID
        let resolvedRoom = trimmedRoom.isEmpty ? (record.roomName.isEmpty ? base.roomName : record.roomName) : trimmedRoom
        let resolvedOrg = record.organizationName.isEmpty ? "" : record.organizationName
        let isBusy = (trimmedCastState != nil && !trimmedCastState!.isEmpty && trimmedCastState!.uppercased() != "IDLE")
        let appVersion = trimmedAppVersion.isEmpty ? "1.0.0" : trimmedAppVersion

        return DiscoveredDevice(
            id: resolvedID,
            roomName: resolvedRoom,
            organizationName: resolvedOrg,
            host: base.host,
            port: base.port,
            webPort: base.webPort ?? record.webPort,
            supportedCodecs: base.supportedCodecs,
            displayPixels: parsed.display_px,
            maxResolution: base.maxResolution,
            codecCapabilities: base.codecCapabilities,
            isBusy: isBusy,
            appVersion: appVersion
        )
    }
}

@MainActor
@Observable
public final class ConnectIntentCoordinator {
    public enum QuickConnectOutcome: Sendable, Equatable {
        case connected(DiscoveredDevice)
        case needsWindowPicker(DiscoveredDevice)
        case cancelledByNewerIntent
    }

    public let discovery: DeviceDiscoveryRegistry
    public let castController: CastController
    public var selectedDeviceID: String?
    public private(set) var connectIntentGeneration: UInt64 = 0

    private let probeBootstrap: @Sendable (ResolvedEndpoint) async -> BootstrapProbeMetadata?
    private var inFlightProbeTask: Task<BootstrapProbeMetadata?, Never>?

    public init(
        discovery: DeviceDiscoveryRegistry,
        castController: CastController,
        probeBootstrap: @escaping @Sendable (ResolvedEndpoint) async -> BootstrapProbeMetadata?
    ) {
        self.discovery = discovery
        self.castController = castController
        self.probeBootstrap = probeBootstrap
    }

    @discardableResult
    public func advanceIntent() -> UInt64 {
        connectIntentGeneration &+= 1
        inFlightProbeTask?.cancel()
        inFlightProbeTask = nil
        return connectIntentGeneration
    }

    public func connect(to device: DiscoveredDevice) async {
        advanceIntent()
        selectedDeviceID = device.id
        castController.clampPresets(for: device)
        await castController.connect(to: device)
        if castController.activeTargetDevice?.id == device.id,
           discovery.resolveLockedDevice(id: device.id) == nil {
            discovery.upsertUnicastProbedDevice(device)
        }
    }

    public func disconnect() async {
        advanceIntent()
        await castController.disconnect()
    }

    public func handleSystemSleepOrScreenLock() async {
        advanceIntent()
        await castController.handleSystemSleepOrScreenLock()
    }

    @discardableResult
    public func connectUsingQuickCodeOrAddress(
        _ input: String,
        onNeedsWindowPicker: ((DiscoveredDevice) -> Void)? = nil
    ) async throws -> QuickConnectOutcome {
        guard let device = try await selectUsingQuickCodeOrAddress(input) else {
            return .cancelledByNewerIntent
        }
        castController.clampPresets(for: device)
        if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
            onNeedsWindowPicker?(device)
            return .needsWindowPicker(device)
        } else {
            await castController.connect(to: device)
            return .connected(device)
        }
    }

    /// Resolve for diagnostics and profile selection without starting a capture session.
    public func selectUsingQuickCodeOrAddress(
        _ input: String,
        onDiagnosticsOnly: ((DiscoveredDevice) -> Void)? = nil
    ) async throws -> DiscoveredDevice? {
        let endpoint = try QuickConnectResolver.resolve(input)
        guard !discovery.isSelf(host: endpoint.host, port: endpoint.port) else { throw URLError(.cannotConnectToHost) }
        let myIntent = advanceIntent()
        let controllerOp = castController.currentConnectOperationID

        var diagnosticsOnly = false
        let device: DiscoveredDevice
        let existing = discovery.findDeviceMatching(host: endpoint.host, port: endpoint.port)
        // A saved IP can now belong to a different receiver, including a diagnostics-only Mac.
        if let existing, discovery.hasActiveBonjourService(forDeviceID: existing.id) {
            device = existing
        } else {
            let probe = probeBootstrap
            let probeTask = Task {
                await probe(endpoint)
            }
            inFlightProbeTask = probeTask
            let parsed = await probeTask.value
            if connectIntentGeneration == myIntent {
                inFlightProbeTask = nil
            }
            if let parsed {
                diagnosticsOnly = parsed.diagnostics_only == true
                device = BootstrapProbeMetadata.resolveProbedDevice(from: parsed, endpoint: endpoint)
            } else {
                device = existing ?? DiscoveredDevice.manual(from: endpoint)
            }
        }

        guard connectIntentGeneration == myIntent,
              castController.currentConnectOperationID == controllerOp else {
            return nil
        }

        guard discovery.accepts(device) else { throw URLError(.cannotConnectToHost) }
        if diagnosticsOnly {
            onDiagnosticsOnly?(device)
            return nil
        }
        discovery.upsertManualDevice(device)
        selectedDeviceID = device.id
        return device
    }
}
