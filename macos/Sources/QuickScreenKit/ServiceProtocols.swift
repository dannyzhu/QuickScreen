import Foundation

public struct VirtualDisplayHandle: Sendable, Equatable {
    public let displayID: UInt32
    public let serialNumber: UInt32
    public let deviceID: String
    public let preset: VirtualDisplayPreset

    public init(displayID: UInt32, serialNumber: UInt32, deviceID: String, preset: VirtualDisplayPreset) {
        self.displayID = displayID
        self.serialNumber = serialNumber
        self.deviceID = deviceID
        self.preset = preset
    }
}

/// Raw values match qs_sender_send_video_with_encoder in quickscreen_core.h.
public enum VideoEncoderKind: UInt8, Sendable {
    case unknown = 0
    case hardware = 1
    case software = 2
}

public struct VideoFrameTiming: Sendable, Equatable {
    public var width, height, fps: UInt32
    public var captureUs: UInt64 = 0, scaleUs: UInt64 = 0, pipelineWaitUs: UInt64 = 0, pipelineSkips: UInt64 = 0
    public var targetKbps: UInt32 = 0, burstBytes: UInt32 = 0
    public var gopFrames: UInt32 = 0, minQP: UInt32 = 0
    public var fixedFPS: UInt32 = 0
    public var schedulerLateUs: UInt64 = 0, replacedInputs: UInt64 = 0
    public var refreshRequest: UInt32 = 0
    public var controlsRequested: UInt32 = 0, controlsAccepted: UInt32 = 0, controlsVerified: UInt32 = 0
    public var prepareUs, encodeUs, encodedNs, queueDrops: UInt64

    public init() {
        width = 0
        height = 0
        fps = 0
        prepareUs = 0
        encodeUs = 0
        encodedNs = 0
        queueDrops = 0
    }
}

/// Direct encoder intent and effective cadence. The measured traffic rate is a
/// separate receiver metric and can be much lower for a static desktop.
public struct DirectVideoProfile: Sendable, Equatable {
    public let quality: String
    public let bitrateMode: String
    public let targetKbps, fps: UInt32

    public init(tier: StreamQualityTier, targetKbps: UInt32, fps: UInt32, bitrateMode: String = "abr") {
        self.quality = switch tier {
        case .smooth: "smooth"
        case .high: "hd"
        case .ultra: "original"
        }
        self.targetKbps = targetKbps
        self.fps = fps
        self.bitrateMode = bitrateMode
    }
}

public struct EncodedVideoFrame: Sendable, Equatable {
    public let frameID: UInt32
    public let ptsMs: UInt32
    public let isKeyFrame: Bool
    public let isCodecConfig: Bool
    public let encoder: VideoEncoderKind
    public let codec: VideoCodec
    public let annexBData: Data
    public var timing = VideoFrameTiming()

    public init(
        frameID: UInt32,
        ptsMs: UInt32,
        isKeyFrame: Bool,
        isCodecConfig: Bool = false,
        encoder: VideoEncoderKind = .unknown,
        codec: VideoCodec,
        annexBData: Data
    ) {
        self.frameID = frameID
        self.ptsMs = ptsMs
        self.isKeyFrame = isKeyFrame
        self.isCodecConfig = isCodecConfig
        self.encoder = encoder
        self.codec = codec
        self.annexBData = annexBData
    }
}

/// Requested Direct stereo profile. Capture and playback always use 48 kHz.
public enum DirectAudioQuality: UInt32, CaseIterable, Sendable {
    case khz16 = 16_000, khz24 = 24_000, khz32 = 32_000, khz48 = 48_000

    public var targetKbps: Int {
        switch self {
        case .khz16: 48
        case .khz24: 80
        case .khz32: 112
        case .khz48: 160
        }
    }

    public var displayTitle: String {
        "\(rawValue / 1000) kHz\(self == .khz32 ? " 等效" : "") · \(targetKbps) kbps"
    }
}

public struct EncodedAudioPacket: Sendable, Equatable {
    public let ptsMs: UInt32
    public let sampleRate: Int
    public let channels: Int
    public let payload: Data

    public init(ptsMs: UInt32, sampleRate: Int = 48_000, channels: Int = 2, payload: Data) {
        self.ptsMs = ptsMs
        self.sampleRate = sampleRate
        self.channels = channels
        self.payload = payload
    }
}

public struct CastHandshakeRequest: Sendable, Equatable {
    public let clientID: String
    public let clientName: String
    public let supportedCodecs: [VideoCodec]
    public let desiredMode: CastMode
    public let width: Int
    public let height: Int
    public let fps: Int
    public let audioEnabled: Bool

    public init(
        clientID: String,
        clientName: String,
        supportedCodecs: [VideoCodec] = [.h265, .h264],
        desiredMode: CastMode,
        width: Int,
        height: Int,
        fps: Int = 60,
        audioEnabled: Bool
    ) {
        self.clientID = clientID
        self.clientName = clientName
        self.supportedCodecs = supportedCodecs
        self.desiredMode = desiredMode
        self.width = width
        self.height = height
        self.fps = fps
        self.audioEnabled = audioEnabled
    }
}

public struct SessionWelcome: Sendable, Equatable {
    public let sessionID: String
    public let sessionToken: String
    public let selectedCodec: VideoCodec
    public let udpMediaPort: UInt16
    public let initialBitrateKbps: Int
    public let gracePeriodSeconds: Int

    public init(
        sessionID: String,
        sessionToken: String,
        selectedCodec: VideoCodec,
        udpMediaPort: UInt16,
        initialBitrateKbps: Int,
        gracePeriodSeconds: Int = QuickScreenDefaults.reconnectGraceSeconds
    ) {
        self.sessionID = sessionID
        self.sessionToken = sessionToken
        self.selectedCodec = selectedCodec
        self.udpMediaPort = udpMediaPort
        self.initialBitrateKbps = initialBitrateKbps
        self.gracePeriodSeconds = gracePeriodSeconds
    }
}

public struct SessionResumeOK: Sendable, Equatable {
    public let udpMediaPort: UInt16

    public init(udpMediaPort: UInt16) {
        self.udpMediaPort = udpMediaPort
    }
}

public enum HandshakeOutcome: Sendable, Equatable {
    case welcome(SessionWelcome)
    case pinChallenge(nonce: String)
    case rejected(code: String, currentCaster: String?)
}

public enum DisconnectReason: String, Sendable, Equatable {
    case userDisconnect = "user_disconnect"
    case hostSleep = "host_sleep"
    case graceExpired = "grace_expired"
    case windowClosed = "window_closed"
}

public enum TransportEvent: Sendable, Equatable {
    case forceKeyFrameRequested
    case bitrateHint(targetKbps: Int)
    case rttUpdated(rttMs: Double)
    case transportModeChanged(String)
    case preempted(byClientName: String)
    case terminatedByHost(reason: String)
    case connectionDropped
}

public enum TransportError: Error, Sendable, Equatable, LocalizedError {
    case connectionFailed(String)
    case connectionLost
    case invalidPin
    case busyLocked(currentCaster: String?)
    case untrustedDeviceIdentity(deviceID: String, expectedFingerprint: String, actualFingerprint: String)
    case targetDisplayUnavailable(UInt32)
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return "连接失败：\(msg)"
        case .connectionLost: return "网络连接中断"
        case .invalidPin: return "投屏 PIN 码错误，请重试"
        case .busyLocked(let caster):
            return "电视正在由 \(caster ?? "其他设备") 投屏且已开启先到先得锁定"
        case .untrustedDeviceIdentity(let deviceID, _, let actual):
            return "电视（\(deviceID)）的 TLS 证书指纹已变更（\(actual.prefix(12))…），为防止中间人攻击已阻止连接，请核对设备身份后重新信任。"
        case .targetDisplayUnavailable(let id):
            return "原显示器已断开，请重新选择（显示器 ID \(id) 不可用）。"
        case .protocolError(let msg): return "协议错误：\(msg)"
        }
    }
}

public protocol VirtualDisplayManaging: Sendable {
    var activeDisplay: VirtualDisplayHandle? { get }
    var isHardwareMirrorActive: Bool { get }
    var mirroredPhysicalDisplayID: UInt32? { get }
    func createDisplay(forDeviceID deviceID: String, name: String, preset: VirtualDisplayPreset) throws -> VirtualDisplayHandle
    func startHardwareMirror16x9(physicalDisplayID: UInt32, forDeviceID deviceID: String, name: String) async throws -> VirtualDisplayHandle
    func updatePreset(_ preset: VirtualDisplayPreset) throws
    func destroyDisplay()
    func stopAndDestroyDisplayAsync() async
}

public extension VirtualDisplayManaging {
    var isHardwareMirrorActive: Bool { false }
    var mirroredPhysicalDisplayID: UInt32? { nil }

    func startHardwareMirror16x9(
        physicalDisplayID: UInt32,
        forDeviceID deviceID: String,
        name: String
    ) async throws -> VirtualDisplayHandle {
        try createDisplay(forDeviceID: deviceID, name: name, preset: .hd1080p60)
    }

    func stopAndDestroyDisplayAsync() async {
        destroyDisplay()
    }
}

public enum CaptureTarget: Sendable {
    case display(id: UInt32, preservesAspectRatio: Bool = true)
    case window(id: UInt32, onClosed: @Sendable () -> Void)
}

public protocol ScreenCapturing: Sendable {
    func bindSendQueue(_ queue: MediaSendQueue)
    func supportsHardwareHEVC(width: Int, height: Int, fps: Int) -> Bool
    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws
    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        qualityTier: StreamQualityTier,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws
    func updateEncodingQuality(bitrateKbps: Int, quality: Float)
    func requestKeyFrame()
    func stopCapture() async
}

public extension ScreenCapturing {
    func bindSendQueue(_ queue: MediaSendQueue) {}
    func supportsHardwareHEVC(width: Int, height: Int, fps: Int) -> Bool { true }

    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        qualityTier: StreamQualityTier,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {
        try await startCapture(
            target: target,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            onFrame: onFrame,
            onFallbackAudioPacket: onFallbackAudioPacket
        )
    }

    func updateEncodingQuality(bitrateKbps: Int, quality: Float) {}

    func startCapture(
        displayID: UInt32,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void
    ) async throws {
        try await startCapture(
            target: .display(id: displayID),
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            onFrame: onFrame,
            onFallbackAudioPacket: nil
        )
    }
}

public protocol AudioCapturing: Sendable {
    /// Indicates whether the primary CoreAudio process tap is actively streaming.
    /// When `false` (e.g., waiting for an app PID to register a CoreAudio process object),
    /// an app-scoped `SCStream` fallback audio path may deliver packets without duplicating audio.
    var isPrimaryTapActive: Bool { get }

    func startCapture(
        scope: AudioCaptureScope,
        muteLocalOutput: Bool,
        onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) async throws
    func updateMuteLocalOutput(_ muted: Bool) throws
    func stopCapture()
}

public extension AudioCapturing {
    var isPrimaryTapActive: Bool { true }
}

public protocol CastTransporting: Sendable {
    func displayStateJSON() -> Data?
    func selectDisplay(id: String) async throws
    func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome
    func submitPin(_ pin: String) async throws -> SessionWelcome
    func resumeSession(
        device: DiscoveredDevice,
        sessionID: String,
        sessionToken: String
    ) async throws -> SessionResumeOK
    func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws
    func sendSetAudio(enabled: Bool) async throws
    func sendAudioQuality(_ quality: DirectAudioQuality) async throws
    func sendVideoProfile(_ profile: DirectVideoProfile) async
    func sendVideoFrame(_ frame: EncodedVideoFrame) async
    func sendAudioPacket(_ packet: EncodedAudioPacket) async
    func disconnect(reason: DisconnectReason) async
}

extension CastTransporting {
    public func displayStateJSON() -> Data? { nil }
    public func selectDisplay(id: String) async throws { throw TransportError.protocolError("接收端不支持选择显示器") }
    public func sendVideoProfile(_ profile: DirectVideoProfile) async {}
    // Transports without Direct audio profile negotiation keep their PCM format.
    public func sendAudioQuality(_ quality: DirectAudioQuality) async throws {}
}
