import Foundation
import Observation

public struct BootstrapProbeMetadata: Sendable, Equatable, Decodable {
    public let device_id: String?
    public let room_name: String?
    public let max_res: String?
    public let codec_caps: String?
    public let supported_codecs: [String]?
    public let max_wallpaper_width: Int?
    public let max_wallpaper_height: Int?

    public init(
        device_id: String? = nil,
        room_name: String? = nil,
        max_res: String? = nil,
        codec_caps: String? = nil,
        supported_codecs: [String]? = nil,
        max_wallpaper_width: Int? = nil,
        max_wallpaper_height: Int? = nil
    ) {
        self.device_id = device_id
        self.room_name = room_name
        self.max_res = max_res
        self.codec_caps = codec_caps
        self.supported_codecs = supported_codecs
        self.max_wallpaper_width = max_wallpaper_width
        self.max_wallpaper_height = max_wallpaper_height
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
            supportedCodecs: parsedCodecs.isEmpty ? [.h265, .h264] : parsedCodecs,
            maxResolution: maxRes,
            codecCapabilities: trimmedCodecCaps
        )
        if parsedCodecs.isEmpty && !probeDevice.parsedCodecCapabilities.isEmpty {
            return DiscoveredDevice(
                id: probeDevice.id,
                roomName: probeDevice.roomName,
                organizationName: probeDevice.organizationName,
                host: probeDevice.host,
                port: probeDevice.port,
                supportedCodecs: probeDevice.effectiveSupportedCodecs,
                maxResolution: probeDevice.maxResolution,
                codecCapabilities: probeDevice.codecCapabilities
            )
        }
        return probeDevice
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
        let endpoint = try QuickConnectResolver.resolve(input)
        let myIntent = advanceIntent()
        let controllerOp = castController.currentConnectOperationID

        let device: DiscoveredDevice
        if let existing = discovery.findDeviceMatching(host: endpoint.host, port: endpoint.port) {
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
                device = BootstrapProbeMetadata.resolveProbedDevice(from: parsed, endpoint: endpoint)
            } else {
                device = DiscoveredDevice.manual(from: endpoint)
            }
        }

        guard connectIntentGeneration == myIntent,
              castController.currentConnectOperationID == controllerOp else {
            return .cancelledByNewerIntent
        }

        discovery.upsertManualDevice(device)
        selectedDeviceID = device.id
        castController.clampPresets(for: device)
        if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
            onNeedsWindowPicker?(device)
            return .needsWindowPicker(device)
        } else {
            await castController.connect(to: device)
            return .connected(device)
        }
    }
}
