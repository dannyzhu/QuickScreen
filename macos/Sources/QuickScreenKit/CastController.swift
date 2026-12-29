import Foundation
import Observation

public struct ActiveCastSession: Sendable, Equatable {
    public let device: DiscoveredDevice
    public let sessionID: String
    public let sessionToken: String
    public let codec: VideoCodec
    public let gracePeriodSeconds: Int
    public var mode: CastMode
    public var width: Int
    public var height: Int
    public var fps: Int
    public var displayID: UInt32?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var windowAppName: String?

    public init(
        device: DiscoveredDevice,
        sessionID: String,
        sessionToken: String,
        codec: VideoCodec,
        gracePeriodSeconds: Int = QuickScreenDefaults.reconnectGraceSeconds,
        mode: CastMode,
        width: Int,
        height: Int,
        fps: Int,
        displayID: UInt32? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        windowAppName: String? = nil
    ) {
        self.device = device
        self.sessionID = sessionID
        self.sessionToken = sessionToken
        self.codec = codec
        self.gracePeriodSeconds = gracePeriodSeconds
        self.mode = mode
        self.width = width
        self.height = height
        self.fps = fps
        self.displayID = displayID
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowAppName = windowAppName
    }
}

public enum CastSessionState: Sendable, Equatable {
    case idle
    case connecting(device: DiscoveredDevice)
    case pinRequired(device: DiscoveredDevice, nonce: String)
    case streaming(session: ActiveCastSession)
    case reconnectingGrace(session: ActiveCastSession, remainingSeconds: Int)
    case preempted(by: String)
}

private extension CastSessionState {
    var target: DiscoveredDevice? {
        switch self {
        case .streaming(let s), .reconnectingGrace(let s, _):
            return s.device
        case .connecting(let d), .pinRequired(let d, _):
            return d
        default:
            return nil
        }
    }
}

public enum AudioShareStatus: Sendable, Equatable {
    case off
    case systemAudioActive(localMuted: Bool)
    case appAudioActive(appName: String, localMuted: Bool)
    case waitingForAppAudio(appName: String)
    case videoOnlySilent(reason: String)
}

public struct PendingCertVerification: Sendable, Equatable, Identifiable {
    public var id: String { "\(device.id)-\(actualFingerprint)" }
    public let device: DiscoveredDevice
    public let expectedFingerprint: String
    public let actualFingerprint: String

    public init(device: DiscoveredDevice, expectedFingerprint: String, actualFingerprint: String) {
        self.device = device
        self.expectedFingerprint = expectedFingerprint
        self.actualFingerprint = actualFingerprint
    }
}

private struct CaptureTargetPlan: Sendable, Equatable {
    let mode: CastMode
    let window: ShareableWindowInfo?
    let mirrorDisplayID: UInt32?
    let mirrorAspectMode: MirrorAspectMode
    let requestedPreset: VirtualDisplayPreset
    var extendPreset: VirtualDisplayPreset
    let mirrorResolutionPreset: MirrorResolutionPreset
    let windowResolutionPreset: MirrorResolutionPreset
    let audioEnabled: Bool

    var audioScope: AudioCaptureScope? {
        switch mode {
        case .mirror, .extend:
            return .systemGlobal
        case .appWindow:
            guard let window else { return nil }
            return .application(pid: window.owningPID)
        }
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }

    func ifEnabled(_ action: () -> Void) {
        lock.withLock { if value { action() } }
    }
}

@MainActor
@Observable
public final class CastController {
    public static let windowClosedErrorMessage = "所共享的应用窗口已关闭，投屏已自动结束"
    public static let hostTerminatedErrorMessage = "电视端已结束本次投屏"

    @ObservationIgnored public var onConnected: ((DiscoveredDevice) -> Void)?
    @ObservationIgnored public var onTargetChanged: ((DiscoveredDevice?) -> Void)?
    public private(set) var state: CastSessionState = .idle {
        didSet {
            if oldValue.target?.id != state.target?.id { onTargetChanged?(state.target) }
        }
    }
    public private(set) var lastError: String?
    public private(set) var telemetry: TelemetrySnapshot = TelemetrySnapshot()
    public private(set) var physicalDisplays: [PhysicalDisplayInfo] = []
    public private(set) var shareableWindows: [ShareableWindowInfo] = []
    public private(set) var isSubmittingPin: Bool = false
    public private(set) var audioShareStatus: AudioShareStatus = .off
    public private(set) var pendingCertVerification: PendingCertVerification?

    public var selectedMode: CastMode = .extend
    public var selectedPreset: VirtualDisplayPreset = .hd1080p60
    public var selectedMirrorDisplayID: UInt32? {
        didSet {
            if !isAutoSeedingMirrorDisplay {
                hasExplicitMirrorSelection = (selectedMirrorDisplayID != nil)
            }
        }
    }
    public var selectedWindowID: UInt32?
    public var mirrorAspectMode: MirrorAspectMode = .keepNative
    public var mirrorResolutionPreset: MirrorResolutionPreset = .hd1080p
    public var windowResolutionPreset: MirrorResolutionPreset = .hd1080p
    public var qualityTier: StreamQualityTier = .high
    public var audioToTVEnabled: Bool = false
    public var dualAudioEnabled: Bool = false
    public internal(set) var audioQuality: DirectAudioQuality = .khz24

    public let clientID: String
    public let clientName: String
    public let sessionClock: SessionMediaClock

    private let virtualDisplay: any VirtualDisplayManaging
    private let screenCapturer: any ScreenCapturing
    private let audioCapturer: any AudioCapturing
    private let transport: any CastTransporting
    private let certStore: TrustedDeviceCertStore?
    private let physicalDisplaysProvider: @Sendable () -> [PhysicalDisplayInfo]
    private let shareableWindowsProvider: @Sendable () async -> [ShareableWindowInfo]
    private let graceTickInterval: Duration
    private let graceDurationOverride: Duration?
    private let resumeAttemptTimeout: Duration
    private let sendQueue: MediaSendQueue
    @ObservationIgnored private var videoProfile: DirectVideoProfile?
    @ObservationIgnored private var profileTask: Task<Void, Never>?

    private var graceTask: Task<Void, Never>?
    private var activeSession: ActiveCastSession? {
        didSet { if activeSession == nil { clearRemoteDisplay() } }
    }
    public private(set) var remoteDisplay: DisplayState?
    public private(set) var desktopShortEdge = 0
    // A preset chosen before the handshake still applies when the receiver
    // publishes its display. Explicit per-screen choices (including auto) win.
    private var desktopScaleOverride: Int?
    private var presetScale: Int {
        switch selectedPreset {
        case .uhd4KHiDPI: 200
        case .uhd4K2KHiDPI: 150
        case .uhd4K60: 100
        default: 0
        }
    }
    public var desktopScale: Int { desktopScaleOverride ?? presetScale }
    @ObservationIgnored public var screenPreferences: DevicePreferences?
    @ObservationIgnored private var desktopDefault: DesktopPreference?
    @ObservationIgnored private var pendingDesktopEdit = false
    @ObservationIgnored private var displayPoll: Task<Void, Never>?
    @ObservationIgnored private var lastDisplayData: Data?

    private var activeAudioScope: AudioCaptureScope?
    private var captureGeneration: UInt64 = 0
    private var switchingGeneration: UInt64?
    private var connectOperationID: UInt64 = 0
    private var activeConnectOwnerID: UInt64?
    private var transportOwnerOpID: UInt64? = nil
    private var virtualDisplayOwnerOpID: UInt64? = nil
    private var pendingPinPlan: CaptureTargetPlan? = nil
    private var pendingConnectDeviceAwaitingWindow: DiscoveredDevice? = nil
    private let activeCaptureToken = ActiveCaptureTokenBox(nil)
    private var isAutoSeedingMirrorDisplay: Bool = false
    private var hasExplicitMirrorSelection: Bool = false
    @ObservationIgnored private var primaryAudioGate = AtomicBoolBox(false)
    private let fallbackAudioGate = AtomicBoolBox(false)
    private var frameCounter: Int = 0
    private var lastFpsSampleDate: Date = Date()

    public init(
        virtualDisplay: any VirtualDisplayManaging,
        screenCapturer: any ScreenCapturing,
        audioCapturer: any AudioCapturing,
        transport: any CastTransporting,
        certStore: TrustedDeviceCertStore? = nil,
        clientID: String = "mac-\(UUID().uuidString.prefix(8).lowercased())",
        clientName: String = Host.current().localizedName ?? "Mac",
        physicalDisplaysProvider: @escaping @Sendable () -> [PhysicalDisplayInfo] = { [] },
        shareableWindowsProvider: @escaping @Sendable () async -> [ShareableWindowInfo] = { [] },
        sessionClock: SessionMediaClock = SessionMediaClock(),
        graceTickInterval: Duration = .seconds(1),
        graceDurationOverride: Duration? = nil,
        resumeAttemptTimeout: Duration = .seconds(3)
    ) {
        self.virtualDisplay = virtualDisplay
        self.screenCapturer = screenCapturer
        self.audioCapturer = audioCapturer
        self.transport = transport
        self.certStore = certStore
        self.clientID = clientID
        self.clientName = clientName
        self.physicalDisplaysProvider = physicalDisplaysProvider
        self.shareableWindowsProvider = shareableWindowsProvider
        self.sessionClock = sessionClock
        self.graceTickInterval = graceTickInterval
        self.graceDurationOverride = graceDurationOverride
        self.resumeAttemptTimeout = resumeAttemptTimeout
        self.sendQueue = MediaSendQueue(
            transport: transport,
            maxVideoFrames: 8,
            maxAudioPackets: 32,
            activeTokenBox: activeCaptureToken,
            onVideoFrameDropped: { [screenCapturer] in
                screenCapturer.requestKeyFrame()
            }
        )
        screenCapturer.bindSendQueue(sendQueue)
        refreshPhysicalDisplays()
    }

    public var selectedWindow: ShareableWindowInfo? {
        guard let id = selectedWindowID else { return nil }
        return shareableWindows.first(where: { $0.id == id })
    }

    public var isSelectedMirrorDisplayMissing: Bool {
        guard let id = selectedMirrorDisplayID else { return false }
        return !physicalDisplays.contains(where: { $0.id == id })
    }

    public static func normalizedWindowResolution(
        sourceWidth: Int,
        sourceHeight: Int,
        maxWidth: Int = 1920,
        maxHeight: Int = 1080,
        minWidth: Int = 320,
        minHeight: Int = 240
    ) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else {
            return (maxWidth, maxHeight)
        }
        let scale = min(
            1.0,
            min(Double(maxWidth) / Double(sourceWidth), Double(maxHeight) / Double(sourceHeight))
        )
        let scaledW = Int((Double(sourceWidth) * scale).rounded())
        let scaledH = Int((Double(sourceHeight) * scale).rounded())
        let clampedW = min(maxWidth, max(minWidth, scaledW))
        let clampedH = min(maxHeight, max(minHeight, scaledH))
        let evenW = max(minWidth, (clampedW / 2) * 2)
        let evenH = max(minHeight, (clampedH / 2) * 2)
        return (evenW, evenH)
    }

    public func refreshPhysicalDisplays() {
        let displays = physicalDisplaysProvider()
        physicalDisplays = displays
        // Only auto-pick default display when user has never explicitly selected one
        if selectedMirrorDisplayID == nil && !hasExplicitMirrorSelection {
            isAutoSeedingMirrorDisplay = true
            selectedMirrorDisplayID = displays.first(where: { $0.isMain })?.id ?? displays.first?.id
            isAutoSeedingMirrorDisplay = false
        }
    }

    public func refreshShareableWindows() async {
        let windows = await shareableWindowsProvider()
        shareableWindows = windows
        if let id = selectedWindowID,
           !windows.contains(where: { $0.id == id }),
           !isCasting {
            selectedWindowID = nil
        }
    }

    public func selectShareableWindow(_ window: ShareableWindowInfo) async {
        if !shareableWindows.contains(where: { $0.id == window.id }) {
            shareableWindows.append(window)
        }
        selectedWindowID = window.id
        lastError = nil

        if activeSession != nil, selectedMode == .appWindow, case .streaming = state {
            await switchMode(to: .appWindow)
            return
        }

        if selectedMode == .appWindow {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public var currentConnectOperationID: UInt64 {
        connectOperationID
    }

    public var isCasting: Bool {
        switch state {
        case .streaming, .reconnectingGrace:
            return true
        default:
            return false
        }
    }

    public var activeTargetDevice: DiscoveredDevice? { state.target }

    public func clampPresets(for targetDevice: DiscoveredDevice?) {
        let clampedExtend = selectedPreset.clamped(to: targetDevice)
        if selectedPreset != clampedExtend {
            selectedPreset = clampedExtend
        }
        let clampedMirror = mirrorResolutionPreset.clamped(to: targetDevice)
        if mirrorResolutionPreset != clampedMirror {
            mirrorResolutionPreset = clampedMirror
        }
        let clampedWindow = windowResolutionPreset.clamped(to: targetDevice)
        if windowResolutionPreset != clampedWindow {
            windowResolutionPreset = clampedWindow
        }
    }

    private func clearRemoteDisplay() {
        displayPoll?.cancel()
        displayPoll = nil
        lastDisplayData = nil
        remoteDisplay = nil
    }

    public func resetDesktopOptions() {
        guard activeSession == nil else { return }
        desktopScaleOverride = nil
        desktopShortEdge = 0
        pendingDesktopEdit = false
        desktopDefault = nil
    }

    private func identity(_ device: DiscoveredDevice) -> DevicePreferenceIdentity? {
        DevicePreferenceIdentity(device, verifiedFingerprint: certStore?.expectedFingerprint(for: device))
    }

    private var desktopOptions: DesktopPreference {
        DesktopPreference(shortEdge: desktopShortEdge, scale: desktopScale, quality: qualityTier)
    }

    private func rememberDesktop() {
        guard let device = activeSession?.device, let target = remoteDisplay?.current,
              let owner = identity(device), let screenPreferences else { return }
        do { try screenPreferences.saveScreen(desktopOptions, for: owner, displayID: target.id) }
        catch { lastError = "无法保存目标显示器偏好。" }
    }

    private func loadDesktop(_ device: DiscoveredDevice) {
        guard let target = remoteDisplay?.current else { return }
        if desktopDefault == nil { desktopDefault = DesktopPreference(scale: presetScale, quality: qualityTier) }
        if pendingDesktopEdit { return }
        let saved = identity(device).flatMap { screenPreferences?.screen(for: $0, displayID: target.id) }
        guard let pref = saved ?? desktopDefault else { return }
        desktopScaleOverride = pref.scale
        desktopShortEdge = pref.shortEdge
        qualityTier = pref.quality
    }

    public func updateDesktop(shortEdge: Int? = nil, scale: Int? = nil) async {
        let before = desktopOptions
        if let shortEdge, [0,1080,1440,2160].contains(shortEdge) { desktopShortEdge = shortEdge }
        if let scale, [0,100,150,200].contains(scale) { desktopScaleOverride = scale }
        guard before != desktopOptions else { return }
        guard case .streaming(let session) = state else {
            pendingDesktopEdit = true
            return
        }
        rememberDesktop()
        if session.mode == .extend, let fit = desktopFit(for: session.device, codec: session.codec),
           virtualDisplay.activeDisplay?.preset != fit.preset {
            await switchMode(to: .extend)
        }
    }

    public var activeDesktopFit: DesktopFit? {
        guard case .streaming(let session) = state, session.mode == .extend,
              case .matched(let fit) = virtualDisplay.activeDisplay?.preset else { return nil }
        return fit
    }

    public func desktopFit(for device: DiscoveredDevice, codec: VideoCodec? = nil) -> DesktopFit? {
        let target = remoteDisplay == nil ? device.displayHint : remoteDisplay?.current
        let cap = (codec ?? activeSession?.codec).map { device.resolutionSpec(for: $0) } ?? device.resolutionSpec
        return target?.fit(cap: cap, shortEdge: desktopShortEdge,
                           scalePercent: desktopScale)
    }

    public func selectRemoteDisplay(_ id: String) async {
        guard case .streaming = state, let displays = remoteDisplay, displays.current?.id != id,
              displays.choices.contains(where: { $0.id == id }) else { return }
        do { try await transport.selectDisplay(id: id) }
        catch { lastError = error.localizedDescription }
    }

    private func readDisplay() {
        guard let data = transport.displayStateJSON(), data != lastDisplayData, data.count <= 65536,
              let value = try? JSONDecoder().decode(DisplayState.self, from: data),
              value.choices.count <= 32, value.current == nil || value.current?.fit() != nil else { return }
        lastDisplayData = data
        remoteDisplay = value
    }

    public func refreshRemoteDisplay() async {
        guard switchingGeneration == nil, case .streaming(let session) = state else { return }
        let previous = remoteDisplay?.current
        readDisplay()
        guard previous != remoteDisplay?.current, remoteDisplay?.current != nil else { return }
        if session.mode != .extend {
            if (session.mode == .mirror ? mirrorResolutionPreset : windowResolutionPreset) == .native {
                await switchMode(to: session.mode)
            }
            return
        }
        let oldTier = qualityTier
        if previous?.id != remoteDisplay?.current?.id { loadDesktop(session.device) }
        if oldTier != qualityTier { updateQualityTier(to: qualityTier) }
        guard let fit = desktopFit(for: session.device, codec: session.codec),
              virtualDisplay.activeDisplay?.preset != fit.preset else { return }
        await switchMode(to: .extend)
    }

    public func connect(to device: DiscoveredDevice) async {
        clearRemoteDisplay()
        let prevOwner = transportOwnerOpID
        let prevDisplayOwner = virtualDisplayOwnerOpID
        connectOperationID &+= 1
        let opID = connectOperationID
        activeConnectOwnerID = opID
        pendingConnectDeviceAwaitingWindow = nil
        pendingPinPlan = nil

        cancelGraceTask()
        lastError = nil
        pendingCertVerification = nil
        isSubmittingPin = false

        if activeSession != nil {
            await teardownPipelineAndTransport(
                reason: .userDisconnect,
                expectedOpID: prevOwner,
                expectedDisplayOpID: prevDisplayOwner
            )
            guard connectOperationID == opID else { return }
        }

        refreshPhysicalDisplays()

        let plannedMirrorDisplayID: UInt32?
        if selectedMode == .mirror {
            do {
                plannedMirrorDisplayID = try requireMirrorDisplayID()
            } catch {
                activeConnectOwnerID = nil
                lastError = error.localizedDescription
                state = .idle
                return
            }
        } else {
            plannedMirrorDisplayID = nil
        }

        let plannedWindow: ShareableWindowInfo?
        if selectedMode == .appWindow {
            if selectedWindow == nil {
                await refreshShareableWindows()
                guard connectOperationID == opID else { return }
            }
            guard let resolvedWindow = selectedWindow else {
                activeConnectOwnerID = nil
                lastError = "请先选择要共享的应用窗口"
                state = .idle
                return
            }
            plannedWindow = resolvedWindow
        } else {
            plannedWindow = nil
        }

        clampPresets(for: device)
        let plan = makeCaptureTargetPlan(
            mode: selectedMode,
            device: device,
            mirrorDisplayID: plannedMirrorDisplayID,
            window: plannedWindow
        )
        state = .connecting(device: device)

        var dims = desiredResolution(for: plan, targetDevice: device)
        var codecs = device.preferredCodecs(forWidth: dims.width, height: dims.height)
        let fallback = device.preferredCodecs(forWidth: dims.width, height: dims.height, hardwareHEVC: false)
        let needsLargeEncoder = max(dims.width,dims.height) > 3840 || min(dims.width,dims.height) > 2160
        if codecs != fallback || (needsLargeEncoder && codecs.first == .h265 && codecs.contains(.h264)) {
            let requested = dims
            let hardware = await Task.detached(priority: .userInitiated) { [screenCapturer] in
                screenCapturer.supportsHardwareHEVC(width: requested.width, height: requested.height, fps: requested.fps)
            }.value
            guard connectOperationID == opID else { return }
            if !hardware {
                codecs = fallback
                if needsLargeEncoder, codecs.contains(.h264) {
                    codecs = [.h264] + codecs.filter { $0 != .h264 }
                    var compatible = plan
                    if plan.mode == .extend, let fit = desktopFit(for: device, codec: .h264) {
                        compatible.extendPreset = fit.preset
                    }
                    dims = desiredResolution(for: compatible, targetDevice: device, preferredCodec: .h264)
                }
            }
        }
        let request = CastHandshakeRequest(
            clientID: clientID,
            clientName: clientName,
            supportedCodecs: codecs,
            desiredMode: plan.mode,
            width: dims.width,
            height: dims.height,
            fps: dims.fps,
            audioEnabled: plan.audioEnabled
        )

        transportOwnerOpID = opID

        do {
            let outcome = try await transport.connect(device: device, request: request) { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.transportOwnerOpID == opID else { return }
                    await self.handleTransportEvent(event)
                }
            }

            guard connectOperationID == opID, planMatchesCurrentSelection(plan) else {
                // Late handshake response after cancel/sleep/new-connect/target-mutation:
                // tear down only if this operation still owns the transport.
                if transportOwnerOpID == opID {
                    transportOwnerOpID = nil
                    await transport.disconnect(reason: .userDisconnect)
                }
                if connectOperationID == opID {
                    activeConnectOwnerID = nil
                    state = .idle
                }
                return
            }

            switch outcome {
            case .welcome(let welcome):
                do {
                    try await startStreamingPipeline(device: device, welcome: welcome, opID: opID, plan: plan)
                } catch is CancellationError {
                    return
                } catch {
                    guard connectOperationID == opID else { return }
                    await teardownPipelineAndTransport(reason: .userDisconnect, expectedOpID: opID, expectedDisplayOpID: opID)
                    if connectOperationID == opID {
                        activeConnectOwnerID = nil
                        lastError = error.localizedDescription
                        state = .idle
                    }
                }
            case .pinChallenge(let nonce):
                pendingPinPlan = plan
                state = .pinRequired(device: device, nonce: nonce)
            case .rejected(let code, let currentCaster):
                if transportOwnerOpID == opID {
                    transportOwnerOpID = nil
                }
                activeConnectOwnerID = nil
                if code == "BUSY_LOCKED" {
                    lastError = TransportError.busyLocked(currentCaster: currentCaster).localizedDescription
                } else {
                    lastError = "连接被电视拒绝（\(code)）"
                }
                state = .idle
            }
        } catch is CancellationError {
            return
        } catch let error as TransportError {
            guard connectOperationID == opID else { return }
            if transportOwnerOpID == opID {
                transportOwnerOpID = nil
            }
            activeConnectOwnerID = nil
            if case .untrustedDeviceIdentity(_, let expected, let actual) = error {
                pendingCertVerification = PendingCertVerification(
                    device: device,
                    expectedFingerprint: expected,
                    actualFingerprint: actual
                )
            }
            lastError = error.localizedDescription
            state = .idle
        } catch {
            guard connectOperationID == opID else { return }
            if transportOwnerOpID == opID {
                transportOwnerOpID = nil
            }
            activeConnectOwnerID = nil
            lastError = error.localizedDescription
            state = .idle
        }
    }

    public func connect(usingQuickCodeOrAddress input: String) async {
        do {
            let endpoint = try QuickConnectResolver.resolve(input)
            let device = DiscoveredDevice.manual(from: endpoint)
            await connect(to: device)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func confirmRetrustAndReconnect() async {
        guard let pending = pendingCertVerification else { return }
        pendingCertVerification = nil
        lastError = nil
        certStore?.trust(
            fingerprint: pending.actualFingerprint,
            forDeviceID: pending.device.id,
            host: pending.device.host
        )
        await connect(to: pending.device)
    }

    public func dismissCertVerification() {
        pendingCertVerification = nil
    }

    public func submitPin(_ pin: String) async {
        guard case .pinRequired(let device, _) = state, !isSubmittingPin else { return }
        let opID = connectOperationID
        guard let plan = pendingPinPlan, planMatchesCurrentSelection(plan) else {
            await cancelPinEntry()
            return
        }
        isSubmittingPin = true
        defer { isSubmittingPin = false }
        lastError = nil

        let welcome: SessionWelcome
        do {
            welcome = try await transport.submitPin(pin)
        } catch is CancellationError {
            return
        } catch {
            guard connectOperationID == opID else { return }
            lastError = error.localizedDescription
            // Keep pinRequired state so user can re-enter PIN
            return
        }

        guard connectOperationID == opID, planMatchesCurrentSelection(plan) else {
            if transportOwnerOpID == opID {
                transportOwnerOpID = nil
                await transport.disconnect(reason: .userDisconnect)
            }
            if connectOperationID == opID {
                pendingPinPlan = nil
                activeConnectOwnerID = nil
                state = .idle
            }
            return
        }

        pendingPinPlan = nil

        do {
            try await startStreamingPipeline(device: device, welcome: welcome, opID: opID, plan: plan)
        } catch is CancellationError {
            return
        } catch {
            guard connectOperationID == opID else { return }
            await teardownPipelineAndTransport(reason: .userDisconnect, expectedOpID: opID, expectedDisplayOpID: opID)
            if connectOperationID == opID {
                activeConnectOwnerID = nil
                lastError = error.localizedDescription
                state = .idle
            }
        }
    }

    public func cancelPinEntry() async {
        guard case .pinRequired = state else { return }
        let prevOwner = transportOwnerOpID
        connectOperationID &+= 1
        activeConnectOwnerID = nil
        pendingPinPlan = nil
        pendingConnectDeviceAwaitingWindow = nil
        isSubmittingPin = false
        state = .idle
        if let prevOwner, transportOwnerOpID == prevOwner {
            transportOwnerOpID = nil
            await transport.disconnect(reason: .userDisconnect)
        }
    }

    public func switchMode(to newMode: CastMode) async {
        guard var session = activeSession, case .streaming = state else {
            selectedMode = newMode
            await handleTargetMutationWhileNotStreaming()
            return
        }
        let opID = connectOperationID
        let initialGeneration = captureGeneration

        let plannedWindow: ShareableWindowInfo?
        if newMode == .appWindow {
            if selectedWindow == nil {
                await refreshShareableWindows()
                guard connectOperationID == opID, captureGeneration == initialGeneration, activeSession != nil else { return }
            }
            guard let resolvedWindow = selectedWindow else {
                lastError = "请先选择要共享的应用窗口"
                return
            }
            plannedWindow = resolvedWindow
        } else {
            plannedWindow = nil
        }

        clampPresets(for: session.device)
        if newMode == .mirror {
            refreshPhysicalDisplays()
        }
        selectedMode = newMode
        if newMode == .extend && session.mode != .extend { loadDesktop(session.device) }
        var plan = makeCaptureTargetPlan(
            mode: newMode,
            device: session.device,
            mirrorDisplayID: newMode == .mirror ? selectedMirrorDisplayID : nil,
            window: plannedWindow
        )

        // An extended-desktop resize keeps the same system audio scope. All
        // other target changes must revoke both capture callbacks first.
        let resize = session.mode == .extend && plan.mode == .extend && activeAudioScope == .systemGlobal
            && audioToTVEnabled && primaryAudioGate.get()
        captureGeneration &+= 1
        let generation = captureGeneration
        switchingGeneration = generation
        defer {
            if switchingGeneration == generation { switchingGeneration = nil }
        }
        if resize {
            setCaptureToken(ActiveCaptureToken(opID: opID, generation: generation))
            sendQueue.clearPendingVideo()
        } else {
            setCaptureToken(nil)
            primaryAudioGate.set(false)
            fallbackAudioGate.set(false)
            sendQueue.reset()
            audioCapturer.stopCapture()
            activeAudioScope = nil
            audioShareStatus = .off
        }
        await screenCapturer.stopCapture()
        guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else { return }

        do {
            let captureTarget: CaptureTarget
            let desiredAudioScope: AudioCaptureScope
            let activeDisplayID: UInt32?
            let activeWindow: ShareableWindowInfo?

            switch plan.mode {
            case .extend:
                let displayID: UInt32
                if virtualDisplay.isHardwareMirrorActive {
                    await destroyOwnedVirtualDisplayAsync(expectedOwner: opID)
                    guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else { return }
                    virtualDisplayOwnerOpID = opID
                    let handle = try virtualDisplay.createDisplay(forDeviceID: session.device.id, name: session.device.roomName, preset: plan.extendPreset)
                    displayID = handle.displayID
                } else if let existing = virtualDisplay.activeDisplay {
                    virtualDisplayOwnerOpID = opID
                    do {
                        try virtualDisplay.updatePreset(plan.extendPreset)
                    } catch {
                        guard case .matched = plan.extendPreset, session.mode == .extend,
                              connectOperationID == opID, captureGeneration == generation else { throw error }
                        try virtualDisplay.updatePreset(existing.preset)
                        plan.extendPreset = existing.preset
                        lastError = "系统无法启用新分辨率，已恢复原副屏 \(session.width)×\(session.height)。可选择较低档位。"
                    }
                    displayID = existing.displayID
                } else {
                    virtualDisplayOwnerOpID = opID
                    let handle = try virtualDisplay.createDisplay(forDeviceID: session.device.id, name: session.device.roomName, preset: plan.extendPreset)
                    displayID = handle.displayID
                }
                captureTarget = .display(id: displayID)
                desiredAudioScope = .systemGlobal
                activeDisplayID = displayID
                activeWindow = nil

            case .mirror:
                if plan.mirrorAspectMode == .fit16x9 {
                    let physicalMirrorID = try requireMirrorDisplayID(preferredID: plan.mirrorDisplayID)
                    let displayID: UInt32
                    if virtualDisplay.isHardwareMirrorActive,
                       virtualDisplay.mirroredPhysicalDisplayID == physicalMirrorID,
                       let existing = virtualDisplay.activeDisplay {
                        virtualDisplayOwnerOpID = opID
                        displayID = existing.displayID
                    } else {
                        if virtualDisplay.activeDisplay != nil {
                            await destroyOwnedVirtualDisplayAsync(expectedOwner: opID)
                            guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else { return }
                        }
                        virtualDisplayOwnerOpID = opID
                        let handle = try await virtualDisplay.startHardwareMirror16x9(
                            physicalDisplayID: physicalMirrorID,
                            forDeviceID: session.device.id,
                            name: session.device.roomName
                        )
                        guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else {
                            await cleanupOrphanedHardwareMirrorIfNeeded(handle: handle, opID: opID)
                            if captureGeneration == generation {
                                await stopOwnedCaptureResources(expectedOpID: opID)
                            }
                            return
                        }
                        displayID = handle.displayID
                    }
                    captureTarget = .display(id: displayID, preservesAspectRatio: true)
                    desiredAudioScope = .systemGlobal
                    activeDisplayID = displayID
                    activeWindow = nil
                } else {
                    await destroyOwnedVirtualDisplayAsync(expectedOwner: opID)
                    guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else { return }
                    let mirrorID = try requireMirrorDisplayID(preferredID: plan.mirrorDisplayID)
                    captureTarget = .display(id: mirrorID, preservesAspectRatio: true)
                    desiredAudioScope = .systemGlobal
                    activeDisplayID = mirrorID
                    activeWindow = nil
                }

            case .appWindow:
                await destroyOwnedVirtualDisplayAsync(expectedOwner: opID)
                guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else { return }
                guard let window = plan.window else {
                    throw TransportError.protocolError("请先选择要共享的应用窗口")
                }
                captureTarget = .window(id: window.id) { [weak self] in
                    Task { @MainActor [weak self] in
                        await self?.handleActiveWindowClosed(generation: generation)
                    }
                }
                desiredAudioScope = .application(pid: window.owningPID)
                activeDisplayID = nil
                activeWindow = window
            }

            let dims = desiredResolution(for: plan, targetDevice: session.device, preferredCodec: session.codec)
            // The receiver session is unchanged. Keep both streams on its original timeline.
            try await transport.sendSwitchMode(mode: plan.mode, width: dims.width, height: dims.height, fps: dims.fps)
            guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else {
                if captureGeneration == generation {
                    await stopOwnedCaptureResources(expectedOpID: opID)
                }
                return
            }

            try await startCaptureForTarget(
                target: captureTarget,
                width: dims.width,
                height: dims.height,
                fps: dims.fps,
                codec: session.codec,
                opID: opID,
                generation: generation,
                enableFallbackAudio: (plan.mode == .appWindow)
            )
            guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else {
                if captureGeneration == generation {
                    await stopOwnedCaptureResources(expectedOpID: opID)
                }
                return
            }

            if !resize || !audioToTVEnabled {
                await configureAudioForActiveSession(
                    mode: plan.mode, scope: desiredAudioScope, appName: activeWindow?.appName,
                    audioEnabled: audioToTVEnabled, opID: opID, generation: generation
                )
            }
            guard connectOperationID == opID, captureGeneration == generation, activeSession != nil, planMatchesCurrentSelection(plan) else {
                if captureGeneration == generation {
                    await stopOwnedCaptureResources(expectedOpID: opID)
                }
                return
            }

            session.mode = plan.mode
            session.width = dims.width
            session.height = dims.height
            session.fps = dims.fps
            session.displayID = activeDisplayID
            session.windowID = activeWindow?.id
            session.windowTitle = activeWindow?.displayTitle
            session.windowAppName = activeWindow?.appName
            activeSession = session
            telemetry.bitrateKbps = StreamQualityTier.recommendedBitrateKbps(
                width: dims.width,
                height: dims.height,
                codec: session.codec,
                qualityTier: qualityTier
            )
            state = .streaming(session: session)
        } catch is CancellationError {
            return
        } catch {
            guard connectOperationID == opID, captureGeneration == generation else { return }
            // Atomic failure teardown: never leave stale audio, virtual display, or transport active.
            await teardownPipelineAndTransport(reason: .userDisconnect, expectedOpID: opID, expectedDisplayOpID: opID)
            if connectOperationID == opID {
                activeConnectOwnerID = nil
                lastError = error.localizedDescription
                state = .idle
            }
        }
    }

    public func updateExtendPreset(to preset: VirtualDisplayPreset) async {
        let clamped = preset.clamped(to: activeTargetDevice)
        guard selectedPreset != clamped else { return }
        selectedPreset = clamped
        if activeSession != nil, selectedMode == .extend, case .streaming = state {
            await switchMode(to: .extend)
            return
        }
        if selectedMode == .extend {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public func selectMirrorDisplay(_ displayID: UInt32) async {
        selectedMirrorDisplayID = displayID
        lastError = nil
        if activeSession != nil, selectedMode == .mirror, case .streaming = state {
            await switchMode(to: .mirror)
            return
        }
        if selectedMode == .mirror {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public func updateMirrorAspectMode(to aspectMode: MirrorAspectMode) async {
        guard mirrorAspectMode != aspectMode else { return }
        mirrorAspectMode = aspectMode
        lastError = nil
        if activeSession != nil, selectedMode == .mirror, case .streaming = state {
            await switchMode(to: .mirror)
            return
        }
        if selectedMode == .mirror {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public func updateMirrorResolutionPreset(to preset: MirrorResolutionPreset) async {
        let clamped = preset.clamped(to: activeTargetDevice)
        guard mirrorResolutionPreset != clamped else { return }
        mirrorResolutionPreset = clamped
        lastError = nil
        if activeSession != nil, selectedMode == .mirror, case .streaming = state {
            await switchMode(to: .mirror)
            return
        }
        if selectedMode == .mirror {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public func updateWindowResolutionPreset(to preset: MirrorResolutionPreset) async {
        let clamped = preset.clamped(to: activeTargetDevice)
        guard windowResolutionPreset != clamped else { return }
        windowResolutionPreset = clamped
        lastError = nil
        if activeSession != nil, selectedMode == .appWindow, case .streaming = state {
            await switchMode(to: .appWindow)
            return
        }
        if selectedMode == .appWindow {
            await handleTargetMutationWhileNotStreaming()
        }
    }

    public func updateQualityTier(to tier: StreamQualityTier) {
        qualityTier = tier
        if activeSession?.mode == .extend { rememberDesktop() }
        if let session = activeSession {
            let targetKbps = StreamQualityTier.recommendedBitrateKbps(
                width: session.width,
                height: session.height,
                codec: session.codec,
                qualityTier: tier
            )
            screenCapturer.updateEncodingQuality(bitrateKbps: targetKbps, quality: tier.encoderQuality)
            screenCapturer.requestKeyFrame()
            telemetry.bitrateKbps = targetKbps
            updateVideoTarget(targetKbps)
        }
    }

    public func updateAudioQuality(to quality: DirectAudioQuality) async {
        guard quality != audioQuality else { return }
        audioQuality = quality
        guard case .streaming = state else { return }
        await applyAudioQuality(opID: connectOperationID, generation: captureGeneration)
    }

    private func applyAudioQuality(opID: UInt64, generation: UInt64) async {
        while opID == connectOperationID, generation == captureGeneration, activeSession != nil {
            let requested = audioQuality
            do {
                try await transport.sendAudioQuality(requested)
            } catch {
                guard opID == connectOperationID, generation == captureGeneration, requested == audioQuality else { return }
                lastError = "音质设置未生效：\(error.localizedDescription)"
                return
            }
            // A slower request may finish after a more recent selection.
            if requested == audioQuality { return }
        }
    }

    public func setAudioToTV(_ enabled: Bool) async {
        if !enabled {
            // R3: Immediately and synchronously halt ALL audio capture & flush queued audio
            // BEFORE awaiting SET_AUDIO signaling. Even if signaling fails, audio stays OFF.
            audioToTVEnabled = false
            primaryAudioGate.set(false)
            fallbackAudioGate.set(false)
            audioCapturer.stopCapture()
            activeAudioScope = nil
            sendQueue.clearPendingAudio()
            audioShareStatus = .off

            guard activeSession != nil, case .streaming = state else { return }
            do {
                try await transport.sendSetAudio(enabled: false)
            } catch {
                lastError = error.localizedDescription
            }
            return
        }

        audioToTVEnabled = true
        fallbackAudioGate.set(false)
        guard let session = activeSession, case .streaming = state else { return }
        let opID = connectOperationID
        let generation = captureGeneration

        do {
            try await transport.sendSetAudio(enabled: true)
            // During a hot switch the committed session still describes the old source.
            // The switch applies the latest preference to the new target after capture starts.
            guard connectOperationID == opID, captureGeneration == generation,
                  switchingGeneration != generation, activeSession != nil, audioToTVEnabled else { return }
            guard let scope = resolvedAudioScope(for: session) else {
                audioShareStatus = .videoOnlySilent(reason: "未找到目标应用音频范围")
                return
            }
            await configureAudioForActiveSession(
                mode: session.mode,
                scope: scope,
                appName: session.windowAppName,
                audioEnabled: true,
                opID: opID,
                generation: generation
            )
        } catch {
            // Audio signaling failure must NOT tear down video casting per spec 4.2
            audioShareStatus = .videoOnlySilent(reason: error.localizedDescription)
            lastError = error.localizedDescription
        }
    }

    public func setDualAudio(_ enabled: Bool) async {
        dualAudioEnabled = enabled
        guard activeSession != nil, audioToTVEnabled else { return }
        do {
            try audioCapturer.updateMuteLocalOutput(!enabled)
            switch audioShareStatus {
            case .systemAudioActive:
                audioShareStatus = .systemAudioActive(localMuted: !enabled)
            case .appAudioActive(let appName, _):
                audioShareStatus = .appAudioActive(appName: appName, localMuted: !enabled)
            case .off, .waitingForAppAudio, .videoOnlySilent:
                break
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func disconnect() async {
        let prevOwner = transportOwnerOpID
        let prevDisplayOwner = virtualDisplayOwnerOpID
        activeConnectOwnerID = nil
        pendingPinPlan = nil
        pendingConnectDeviceAwaitingWindow = nil
        connectOperationID &+= 1
        let myTeardownEpoch = connectOperationID
        pendingCertVerification = nil
        isSubmittingPin = false
        cancelGraceTask()
        state = .idle
        await teardownPipelineAndTransport(
            reason: .userDisconnect,
            expectedOpID: prevOwner,
            expectedDisplayOpID: prevDisplayOwner
        )
        if connectOperationID == myTeardownEpoch {
            state = .idle
        }
    }

    public func handleSystemSleepOrScreenLock() async {
        let prevOwner = transportOwnerOpID
        let prevDisplayOwner = virtualDisplayOwnerOpID
        let shouldCancelOrTeardown: Bool
        switch state {
        case .connecting, .pinRequired, .streaming, .reconnectingGrace:
            shouldCancelOrTeardown = true
        case .idle, .preempted:
            shouldCancelOrTeardown = (activeSession != nil || graceTask != nil || prevOwner != nil || prevDisplayOwner != nil)
        }

        // Always advance connectOperationID & clear pending transient states even when idle
        // so in-flight quick-connect / IP bootstrap probes cannot complete after sleep/lock.
        connectOperationID &+= 1
        let myTeardownEpoch = connectOperationID
        activeConnectOwnerID = nil
        pendingPinPlan = nil
        pendingConnectDeviceAwaitingWindow = nil
        pendingCertVerification = nil
        isSubmittingPin = false

        guard shouldCancelOrTeardown else { return }

        cancelGraceTask()
        state = .idle
        await teardownPipelineAndTransport(
            reason: .hostSleep,
            expectedOpID: prevOwner,
            expectedDisplayOpID: prevDisplayOwner
        )
        if connectOperationID == myTeardownEpoch {
            state = .idle
        }
    }

    public func clearPreemptedNotice() {
        if case .preempted = state {
            state = .idle
        }
    }

    // MARK: - Private Pipeline

    private func makeCaptureTargetPlan(
        mode: CastMode,
        device: DiscoveredDevice,
        mirrorDisplayID: UInt32?,
        window: ShareableWindowInfo?
    ) -> CaptureTargetPlan {
        CaptureTargetPlan(
            mode: mode,
            window: mode == .appWindow ? window : nil,
            mirrorDisplayID: mode == .mirror ? mirrorDisplayID : nil,
            mirrorAspectMode: mirrorAspectMode,
            requestedPreset: selectedPreset,
            extendPreset: desktopFit(for: device, codec: activeSession?.codec)?.preset ?? selectedPreset.clamped(to: device),
            mirrorResolutionPreset: mirrorResolutionPreset.clamped(to: device),
            windowResolutionPreset: windowResolutionPreset.clamped(to: device),
            audioEnabled: audioToTVEnabled
        )
    }

    private func planMatchesCurrentSelection(_ plan: CaptureTargetPlan) -> Bool {
        guard selectedMode == plan.mode else { return false }
        switch plan.mode {
        case .extend:
            return selectedPreset == plan.requestedPreset
        case .mirror:
            if mirrorAspectMode != plan.mirrorAspectMode { return false }
            if mirrorResolutionPreset != plan.mirrorResolutionPreset { return false }
            if let plannedDisplayID = plan.mirrorDisplayID,
               let currentDisplayID = selectedMirrorDisplayID,
               currentDisplayID != plannedDisplayID {
                return false
            }
            return true
        case .appWindow:
            if windowResolutionPreset != plan.windowResolutionPreset { return false }
            guard let plannedWindow = plan.window else { return false }
            return selectedWindowID == plannedWindow.id
        }
    }

    private func handleTargetMutationWhileNotStreaming() async {
        let targetDevice: DiscoveredDevice
        let shouldTeardownExistingAttempt: Bool
        switch state {
        case .connecting(let device), .pinRequired(let device, _):
            targetDevice = device
            shouldTeardownExistingAttempt = true
        case .idle:
            guard let parked = pendingConnectDeviceAwaitingWindow else { return }
            targetDevice = parked
            shouldTeardownExistingAttempt = false
        case .streaming, .reconnectingGrace, .preempted:
            return
        }

        if shouldTeardownExistingAttempt {
            let prevTransportOwner = transportOwnerOpID
            let prevDisplayOwner = virtualDisplayOwnerOpID
            connectOperationID &+= 1
            let mutationEpoch = connectOperationID
            activeConnectOwnerID = nil
            pendingPinPlan = nil
            isSubmittingPin = false
            cancelGraceTask()

            if selectedMode == .appWindow && selectedWindow == nil {
                pendingConnectDeviceAwaitingWindow = targetDevice
                state = .idle
                await teardownPipelineAndTransport(
                    reason: .userDisconnect,
                    expectedOpID: prevTransportOwner,
                    expectedDisplayOpID: prevDisplayOwner
                )
                if connectOperationID == mutationEpoch {
                    state = .idle
                }
                return
            }

            pendingConnectDeviceAwaitingWindow = nil
            state = .idle
            await teardownPipelineAndTransport(
                reason: .userDisconnect,
                expectedOpID: prevTransportOwner,
                expectedDisplayOpID: prevDisplayOwner
            )
            guard connectOperationID == mutationEpoch else { return }
            await connect(to: targetDevice)
        } else {
            if selectedMode == .appWindow && selectedWindow == nil {
                return
            }
            pendingConnectDeviceAwaitingWindow = nil
            await connect(to: targetDevice)
        }
    }

    private func destroyOwnedVirtualDisplayAsync(expectedOwner: UInt64?) async {
        guard let expectedOwner, virtualDisplayOwnerOpID == expectedOwner else { return }
        virtualDisplayOwnerOpID = nil
        await virtualDisplay.stopAndDestroyDisplayAsync()
    }

    private func destroyOwnedVirtualDisplaySync(expectedOwner: UInt64?) {
        guard let expectedOwner, virtualDisplayOwnerOpID == expectedOwner else { return }
        virtualDisplayOwnerOpID = nil
        virtualDisplay.destroyDisplay()
    }

    private func cleanupOrphanedHardwareMirrorIfNeeded(handle: VirtualDisplayHandle, opID: UInt64) async {
        if virtualDisplayOwnerOpID == opID {
            virtualDisplayOwnerOpID = nil
            await virtualDisplay.stopAndDestroyDisplayAsync()
        } else if virtualDisplayOwnerOpID == nil,
                  virtualDisplay.activeDisplay?.displayID == handle.displayID {
            await virtualDisplay.stopAndDestroyDisplayAsync()
        }
    }

    private func startStreamingPipeline(
        device: DiscoveredDevice,
        welcome: SessionWelcome,
        opID: UInt64,
        plan: CaptureTargetPlan
    ) async throws {
        guard connectOperationID == opID, planMatchesCurrentSelection(plan) else {
            if transportOwnerOpID == opID {
                transportOwnerOpID = nil
                await transport.disconnect(reason: .userDisconnect)
            }
            if connectOperationID == opID {
                activeConnectOwnerID = nil
                state = .idle
            }
            throw CancellationError()
        }

        readDisplay()
        if plan.mode == .extend { loadDesktop(device) }
        var plan = plan
        if plan.mode == .extend, let fit = desktopFit(for: device, codec: welcome.selectedCodec) {
            plan.extendPreset = fit.preset
        }
        captureGeneration &+= 1
        let generation = captureGeneration

        let captureTarget: CaptureTarget
        let desiredAudioScope: AudioCaptureScope
        let activeDisplayID: UInt32?
        let activeWindow: ShareableWindowInfo?

        switch plan.mode {
        case .extend:
            if virtualDisplay.isHardwareMirrorActive {
                virtualDisplayOwnerOpID = nil
                await virtualDisplay.stopAndDestroyDisplayAsync()
                guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
                    if transportOwnerOpID == opID {
                        transportOwnerOpID = nil
                        await transport.disconnect(reason: .userDisconnect)
                    }
                    if connectOperationID == opID {
                        activeConnectOwnerID = nil
                        state = .idle
                    }
                    throw CancellationError()
                }
            }
            virtualDisplayOwnerOpID = opID
            func create(_ preset: VirtualDisplayPreset) throws -> VirtualDisplayHandle {
                try virtualDisplay.createDisplay(forDeviceID: device.id, name: device.roomName, preset: preset)
            }
            let handle: VirtualDisplayHandle
            do {
                handle = try create(plan.extendPreset)
            } catch {
                guard case .matched = plan.extendPreset, !(error is CancellationError),
                      connectOperationID == opID, captureGeneration == generation,
                      let target = remoteDisplay?.current ?? device.displayHint,
                      let lower = target.fit(cap: device.resolutionSpec(for: welcome.selectedCodec),
                                             shortEdge: 1080, scalePercent: 100),
                      lower.preset != plan.extendPreset else { throw error }
                handle = try create(lower.preset)
                plan.extendPreset = lower.preset
                lastError = "系统无法启用所选模式，已按原比例使用 \(lower.width)×\(lower.height)。"
            }
            captureTarget = .display(id: handle.displayID)
            desiredAudioScope = .systemGlobal
            activeDisplayID = handle.displayID
            activeWindow = nil

        case .mirror:
            let mirrorID = try requireMirrorDisplayID(preferredID: plan.mirrorDisplayID)
            if plan.mirrorAspectMode == .fit16x9 {
                virtualDisplayOwnerOpID = opID
                let handle = try await virtualDisplay.startHardwareMirror16x9(
                    physicalDisplayID: mirrorID,
                    forDeviceID: device.id,
                    name: device.roomName
                )
                guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
                    await cleanupOrphanedHardwareMirrorIfNeeded(handle: handle, opID: opID)
                    if connectOperationID == opID && activeConnectOwnerID == opID {
                        activeConnectOwnerID = nil
                    }
                    if captureGeneration == generation {
                        await stopOwnedCaptureResources(expectedOpID: opID)
                    } else if transportOwnerOpID == opID && activeConnectOwnerID == nil {
                        transportOwnerOpID = nil
                        await transport.disconnect(reason: .userDisconnect)
                    }
                    if connectOperationID == opID {
                        state = .idle
                    }
                    throw CancellationError()
                }
                captureTarget = .display(id: handle.displayID, preservesAspectRatio: true)
                activeDisplayID = handle.displayID
            } else {
                if virtualDisplayOwnerOpID != nil {
                    virtualDisplayOwnerOpID = nil
                    await virtualDisplay.stopAndDestroyDisplayAsync()
                    guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
                        if transportOwnerOpID == opID {
                            transportOwnerOpID = nil
                            await transport.disconnect(reason: .userDisconnect)
                        }
                        if connectOperationID == opID {
                            activeConnectOwnerID = nil
                            state = .idle
                        }
                        throw CancellationError()
                    }
                }
                captureTarget = .display(id: mirrorID, preservesAspectRatio: true)
                activeDisplayID = mirrorID
            }
            desiredAudioScope = .systemGlobal
            activeWindow = nil

        case .appWindow:
            if virtualDisplay.activeDisplay != nil {
                virtualDisplayOwnerOpID = nil
                await virtualDisplay.stopAndDestroyDisplayAsync()
                guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
                    if transportOwnerOpID == opID {
                        transportOwnerOpID = nil
                        await transport.disconnect(reason: .userDisconnect)
                    }
                    if connectOperationID == opID {
                        activeConnectOwnerID = nil
                        state = .idle
                    }
                    throw CancellationError()
                }
            }
            guard let window = plan.window else {
                throw TransportError.protocolError("未选择要共享的应用窗口")
            }
            captureTarget = .window(id: window.id) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleActiveWindowClosed(generation: generation)
                }
            }
            desiredAudioScope = .application(pid: window.owningPID)
            activeDisplayID = nil
            activeWindow = window
        }

        guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
            if connectOperationID == opID && activeConnectOwnerID == opID {
                activeConnectOwnerID = nil
            }
            if captureGeneration == generation {
                await stopOwnedCaptureResources(expectedOpID: opID)
            }
            if connectOperationID == opID {
                state = .idle
            }
            throw CancellationError()
        }

        let dims = desiredResolution(for: plan, targetDevice: device, preferredCodec: welcome.selectedCodec)
        let resolvedFromDisplay = switch plan.mode {
        case .extend: if case .matched = plan.extendPreset { true } else { false }
        case .mirror: plan.mirrorResolutionPreset == .native
        case .appWindow: plan.windowResolutionPreset == .native
        }
        if resolvedFromDisplay {
            try await transport.sendSwitchMode(mode: plan.mode, width: dims.width, height: dims.height, fps: dims.fps)
            guard connectOperationID == opID, captureGeneration == generation else { throw CancellationError() }
        }
        let session = ActiveCastSession(
            device: device,
            sessionID: welcome.sessionID,
            sessionToken: welcome.sessionToken,
            codec: welcome.selectedCodec,
            gracePeriodSeconds: welcome.gracePeriodSeconds,
            mode: plan.mode,
            width: dims.width,
            height: dims.height,
            fps: dims.fps,
            displayID: activeDisplayID,
            windowID: activeWindow?.id,
            windowTitle: activeWindow?.displayTitle,
            windowAppName: activeWindow?.appName
        )
        activeSession = session
        telemetry.bitrateKbps = StreamQualityTier.recommendedBitrateKbps(
            width: dims.width,
            height: dims.height,
            codec: welcome.selectedCodec,
            qualityTier: qualityTier
        )
        fallbackAudioGate.set(false)
        sessionClock.reset()
        sendQueue.reset(resetStats: true)

        try await startCaptureForTarget(
            target: captureTarget,
            width: dims.width,
            height: dims.height,
            fps: dims.fps,
            codec: welcome.selectedCodec,
            opID: opID,
            generation: generation,
            enableFallbackAudio: (plan.mode == .appWindow)
        )

        guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
            if connectOperationID == opID && activeConnectOwnerID == opID {
                activeConnectOwnerID = nil
            }
            if captureGeneration == generation {
                await stopOwnedCaptureResources(expectedOpID: opID)
            }
            if connectOperationID == opID {
                state = .idle
            }
            throw CancellationError()
        }

        await restoreAudioAfterHandshake(
            mode: plan.mode,
            scope: desiredAudioScope,
            appName: activeWindow?.appName,
            advertised: plan.audioEnabled,
            opID: opID,
            generation: generation
        )

        guard connectOperationID == opID, captureGeneration == generation, planMatchesCurrentSelection(plan) else {
            if connectOperationID == opID && activeConnectOwnerID == opID {
                activeConnectOwnerID = nil
            }
            if captureGeneration == generation {
                await stopOwnedCaptureResources(expectedOpID: opID)
            }
            if connectOperationID == opID {
                state = .idle
            }
            throw CancellationError()
        }

        state = .streaming(session: session)
        if pendingDesktopEdit && plan.mode == .extend {
            rememberDesktop()
            pendingDesktopEdit = false
        }
        if remoteDisplay != nil {
            displayPoll = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard let self, self.connectOperationID == opID else { return }
                    await self.refreshRemoteDisplay()
                }
            }
        }
        onConnected?(session.device)
    }

    // Audio can change while the handshake, PIN prompt or capture startup is
    // pending. Reconcile that preference before allowing the first packet.
    private func restoreAudioAfterHandshake(
        mode: CastMode, scope: AudioCaptureScope, appName: String?,
        advertised: Bool?, opID: UInt64, generation: UInt64
    ) async {
        var receiverEnabled = advertised
        while connectOperationID == opID, captureGeneration == generation, activeSession != nil {
            let enabled = audioToTVEnabled
            if receiverEnabled != enabled {
                do {
                    try await transport.sendSetAudio(enabled: enabled)
                    receiverEnabled = enabled
                    continue
                } catch {
                    guard connectOperationID == opID, captureGeneration == generation else { return }
                    if enabled != audioToTVEnabled { continue }
                    lastError = error.localizedDescription
                    audioShareStatus = enabled ? .videoOnlySilent(reason: error.localizedDescription) : .off
                    return
                }
            }
            await configureAudioForActiveSession(mode: mode, scope: scope, appName: appName,
                                                 audioEnabled: enabled, opID: opID, generation: generation)
            if enabled == audioToTVEnabled { return }
        }
    }

    private func configureAudioForActiveSession(
        mode: CastMode,
        scope: AudioCaptureScope,
        appName: String?,
        audioEnabled: Bool,
        opID: UInt64,
        generation: UInt64
    ) async {
        await applyAudioQuality(opID: opID, generation: generation)
        guard opID == connectOperationID, generation == captureGeneration, activeSession != nil else { return }
        // Never allow desktop-wide SCStream fallback audio during single-app window sharing.
        fallbackAudioGate.set(false)

        guard audioEnabled && audioToTVEnabled else {
            primaryAudioGate.set(false)
            audioCapturer.stopCapture()
            activeAudioScope = nil
            sendQueue.clearPendingAudio()
            audioShareStatus = .off
            return
        }

        // A mute/unmute cycle shares the video generation. Never reopen an
        // older tap's callback or let its late completion silence a new tap.
        primaryAudioGate.set(false)
        let gate = AtomicBoolBox(true)
        primaryAudioGate = gate
        let tokens = activeCaptureToken
        let queue = sendQueue
        do {
            try await audioCapturer.startCapture(scope: scope, muteLocalOutput: !dualAudioEnabled) { packet in
                gate.ifEnabled {
                    guard let current = tokens.get(), current.opID == opID else { return }
                    queue.enqueueAudio(packet, token: current)
                }
            }
            guard connectOperationID == opID, captureGeneration == generation, gate.get() else { return }
            activeAudioScope = scope

            if mode == .appWindow {
                fallbackAudioGate.set(false)
                let label = (appName?.isEmpty == false ? appName! : "所选应用")
                if audioCapturer.isPrimaryTapActive {
                    audioShareStatus = .appAudioActive(appName: label, localMuted: !dualAudioEnabled)
                } else {
                    audioShareStatus = .waitingForAppAudio(appName: label)
                }
            } else {
                audioShareStatus = .systemAudioActive(localMuted: !dualAudioEnabled)
            }
        } catch {
            guard connectOperationID == opID, captureGeneration == generation, gate.get() else { return }
            // Spec 4.2 + R3: audio failure must not tear down video stream, and MUST leak zero audio!
            primaryAudioGate.set(false)
            fallbackAudioGate.set(false)
            activeAudioScope = nil
            sendQueue.clearPendingAudio()
            audioShareStatus = .videoOnlySilent(reason: error.localizedDescription)
            lastError = "音频捕获未启用（画面投屏正常）：\(error.localizedDescription)"
        }
    }

    private func setCaptureToken(_ token: ActiveCaptureToken?) {
        activeCaptureToken.set(token)
        profileTask?.cancel()
        profileTask = nil
        videoProfile = nil
    }

    private func startCaptureForTarget(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        opID: UInt64,
        generation: UInt64,
        enableFallbackAudio: Bool
    ) async throws {
        guard connectOperationID == opID, captureGeneration == generation else {
            throw CancellationError()
        }

        let token = ActiveCaptureToken(opID: opID, generation: generation)
        let tokenBox = activeCaptureToken
        setCaptureToken(token)
        let targetKbps = StreamQualityTier.recommendedBitrateKbps(
            width: width, height: height, codec: codec, qualityTier: qualityTier
        )
        publishVideoProfile(DirectVideoProfile(tier: qualityTier, targetKbps: UInt32(clamping: targetKbps),
                                               fps: UInt32(clamping: fps)), token: token)

        let queueRef = sendQueue
        let audioCapturerRef = audioCapturer
        let gate = fallbackAudioGate
        // Always keep fallbackAudioGate disabled so desktop-wide SCStream audio never leaks
        gate.set(false)

        let fallbackAudioCallback: (@Sendable (EncodedAudioPacket) -> Void)?
        if enableFallbackAudio {
            fallbackAudioCallback = { packet in
                guard tokenBox.matches(token), gate.get(), !audioCapturerRef.isPrimaryTapActive else { return }
                queueRef.enqueueAudio(packet, token: token)
            }
        } else {
            fallbackAudioCallback = nil
        }

        do {
            try await screenCapturer.startCapture(
                target: target,
                width: width,
                height: height,
                fps: fps,
                codec: codec,
                qualityTier: qualityTier,
                onFrame: { [weak self] frame in
                    guard tokenBox.matches(token) else { return }
                    queueRef.enqueueVideo(frame, token: token)
                    let timing = frame.timing
                    Task { @MainActor [weak self] in
                        guard let self, self.activeCaptureToken.matches(token) else { return }
                        self.reportEncoderTiming(timing, token: token)
                        self.recordEncodedFrame()
                    }
                },
                onFallbackAudioPacket: fallbackAudioCallback
            )
        } catch {
            if connectOperationID == opID && captureGeneration == generation {
                setCaptureToken(nil)
            }
            throw error
        }
    }

    private func stopOwnedCaptureResources(expectedOpID: UInt64) async {
        let targetDisplayOwner = (virtualDisplayOwnerOpID == expectedOpID) ? expectedOpID : nil
        setCaptureToken(nil)
        captureGeneration &+= 1
        primaryAudioGate.set(false)
        fallbackAudioGate.set(false)
        sendQueue.reset()
        audioCapturer.stopCapture()
        activeAudioScope = nil
        audioShareStatus = .off
        await screenCapturer.stopCapture()
        if transportOwnerOpID == expectedOpID && activeConnectOwnerID == nil {
            activeSession = nil
            transportOwnerOpID = nil
            await transport.disconnect(reason: .userDisconnect)
        }
        await destroyOwnedVirtualDisplayAsync(expectedOwner: targetDisplayOwner)
    }

    private func handleActiveWindowClosed(generation: UInt64) async {
        guard generation == captureGeneration, activeSession != nil else { return }
        let prevOwner = transportOwnerOpID
        let prevDisplayOwner = virtualDisplayOwnerOpID
        connectOperationID &+= 1
        let myTeardownEpoch = connectOperationID
        activeConnectOwnerID = nil
        pendingPinPlan = nil
        pendingConnectDeviceAwaitingWindow = nil
        cancelGraceTask()
        await teardownPipelineAndTransport(
            reason: .windowClosed,
            expectedOpID: prevOwner,
            expectedDisplayOpID: prevDisplayOwner
        )
        if connectOperationID == myTeardownEpoch {
            lastError = Self.windowClosedErrorMessage
            state = .idle
        }
    }

    private func updateVideoTarget(_ kbps: Int) {
        guard let token = activeCaptureToken.get(), let last = videoProfile else { return }
        publishVideoProfile(DirectVideoProfile(tier: qualityTier, targetKbps: UInt32(clamping: max(500, kbps)),
                                               fps: last.fps, bitrateMode: last.bitrateMode), token: token)
    }

    private func reportEncoderTiming(_ timing: VideoFrameTiming, token: ActiveCaptureToken) {
        guard timing.targetKbps > 0, timing.fps > 0 else { return }
        // VideoToolbox uses AverageBitRate. DataRateLimits is a burst ceiling,
        // not a constant-rate mode. A rejected property cannot confirm ABR.
        let rejected = timing.controlsRequested & 1 != 0 && (timing.controlsAccepted | timing.controlsVerified) & 1 == 0
        publishVideoProfile(DirectVideoProfile(tier: qualityTier, targetKbps: timing.targetKbps, fps: timing.fps,
                                               bitrateMode: rejected ? "unknown" : "abr"), token: token)
    }

    // One best-effort control writer per capture. Coalesce changes while it
    // waits, and never make either media queue wait for receiver support.
    private func publishVideoProfile(_ profile: DirectVideoProfile, token: ActiveCaptureToken) {
        guard videoProfile != profile else { return }
        videoProfile = profile
        guard profileTask == nil else { return }
        profileTask = Task { [weak self, transport, activeCaptureToken] in
            var sent: DirectVideoProfile?
            while !Task.isCancelled, activeCaptureToken.matches(token),
                  let next = self?.videoProfile, next != sent {
                await transport.sendVideoProfile(next)
                sent = next
            }
            if !Task.isCancelled { self?.profileTask = nil }
        }
    }

    private func recordEncodedFrame() {
        frameCounter += 1
        if case .waitingForAppAudio(let appName) = audioShareStatus,
           audioToTVEnabled,
           audioCapturer.isPrimaryTapActive {
            audioShareStatus = .appAudioActive(appName: appName, localMuted: !dualAudioEnabled)
        }
        let queueStats = sendQueue.stats
        telemetry.droppedVideoFrames = queueStats.droppedVideoFrames
        telemetry.droppedAudioPackets = queueStats.droppedAudioPackets
        let now = Date()
        let elapsed = now.timeIntervalSince(lastFpsSampleDate)
        if elapsed >= 1.0 {
            telemetry.fps = Double(frameCounter) / elapsed
            frameCounter = 0
            lastFpsSampleDate = now
        }
    }

    private func handleTransportEvent(_ event: TransportEvent) async {
        switch event {
        case .forceKeyFrameRequested:
            screenCapturer.requestKeyFrame()
        case .bitrateHint(let kbps):
            guard kbps > 0, activeSession != nil else { return }
            screenCapturer.updateEncodingQuality(bitrateKbps: kbps, quality: qualityTier.encoderQuality)
            telemetry.bitrateKbps = kbps
            updateVideoTarget(kbps)
        case .rttUpdated(let rttMs):
            telemetry.rttMs = rttMs
        case .transportModeChanged(let mode):
            telemetry.transport = mode
        case .preempted(let byClientName):
            // Clear activeSession and transition state SYNCHRONOUSLY before any `await`
            // so a concurrent `.connectionDropped` event can NEVER start reconnect grace!
            let prevDisplayOwner = virtualDisplayOwnerOpID
            cancelGraceTask()
            connectOperationID &+= 1
            activeConnectOwnerID = nil
            transportOwnerOpID = nil
            pendingPinPlan = nil
            pendingConnectDeviceAwaitingWindow = nil
            setCaptureToken(nil)
            captureGeneration &+= 1
            activeSession = nil
            state = .preempted(by: byClientName)
            primaryAudioGate.set(false)
            fallbackAudioGate.set(false)
            sendQueue.reset()
            audioCapturer.stopCapture()
            activeAudioScope = nil
            audioShareStatus = .off
            destroyOwnedVirtualDisplaySync(expectedOwner: prevDisplayOwner)
            telemetry = TelemetrySnapshot()
            await screenCapturer.stopCapture()
        case .terminatedByHost:
            // R4: Host/TV admin intentionally ended the session. Immediately release local audio
            // and virtual display with ZERO reconnect attempts!
            let prevDisplayOwner = virtualDisplayOwnerOpID
            cancelGraceTask()
            connectOperationID &+= 1
            activeConnectOwnerID = nil
            transportOwnerOpID = nil
            pendingPinPlan = nil
            pendingConnectDeviceAwaitingWindow = nil
            setCaptureToken(nil)
            captureGeneration &+= 1
            activeSession = nil
            primaryAudioGate.set(false)
            fallbackAudioGate.set(false)
            sendQueue.reset()
            audioCapturer.stopCapture()
            activeAudioScope = nil
            audioShareStatus = .off
            destroyOwnedVirtualDisplaySync(expectedOwner: prevDisplayOwner)
            telemetry = TelemetrySnapshot()
            state = .idle
            lastError = Self.hostTerminatedErrorMessage
            await screenCapturer.stopCapture()
        case .connectionDropped:
            await beginReconnectGraceWindow()
        }
    }

    private func beginReconnectGraceWindow() async {
        guard let session = activeSession else { return }
        guard graceTask == nil else { return }
        let opID = connectOperationID

        // Advance generation so stopping capture during grace pause doesn't fire window-closed error
        setCaptureToken(nil)
        captureGeneration &+= 1
        let pausedGeneration = captureGeneration
        primaryAudioGate.set(false)
        fallbackAudioGate.set(false)
        sendQueue.reset()
        audioCapturer.stopCapture()
        audioShareStatus = .off
        let totalSeconds = max(1, session.gracePeriodSeconds)
        state = .reconnectingGrace(session: session, remainingSeconds: totalSeconds)
        // Pause screen capture while keeping CGVirtualDisplay & selectedWindowID alive!
        await screenCapturer.stopCapture()
        guard connectOperationID == opID, captureGeneration == pausedGeneration, activeSession != nil else { return }

        graceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let totalDuration = self.graceDurationOverride ?? (self.graceTickInterval * totalSeconds)
            let deadline = clock.now + totalDuration

            while !Task.isCancelled && self.connectOperationID == opID {
                // Verify target display still exists BEFORE attempting resume (never silently fall back!)
                if let fatalTargetError = self.validatePreservedReconnectTarget(for: session) {
                    self.graceTask = nil
                    self.activeConnectOwnerID = nil
                    await self.teardownPipelineAndTransport(reason: .graceExpired, expectedOpID: opID, expectedDisplayOpID: opID)
                    if self.connectOperationID == opID {
                        self.lastError = fatalTargetError.localizedDescription
                        self.state = .idle
                    }
                    return
                }

                let remainingDuration = clock.now.duration(to: deadline)
                guard remainingDuration > .zero else { break }

                let remainingSecs = max(
                    1,
                    min(totalSeconds, Int(ceil(remainingDuration / self.graceTickInterval)))
                )
                self.state = .reconnectingGrace(session: session, remainingSeconds: remainingSecs)

                let attemptTimeout = min(self.resumeAttemptTimeout, remainingDuration)
                do {
                    _ = try await self.resumeSessionWithTimeout(
                        device: session.device,
                        sessionID: session.sessionID,
                        sessionToken: session.sessionToken,
                        timeout: attemptTimeout
                    )

                    guard !Task.isCancelled, self.connectOperationID == opID else {
                        if self.transportOwnerOpID == opID {
                            self.transportOwnerOpID = nil
                            await self.transport.disconnect(reason: .userDisconnect)
                        }
                        return
                    }

                    if let fatalTargetError = self.validatePreservedReconnectTarget(for: session) {
                        self.graceTask = nil
                        self.activeConnectOwnerID = nil
                        await self.teardownPipelineAndTransport(reason: .graceExpired, expectedOpID: opID, expectedDisplayOpID: opID)
                        if self.connectOperationID == opID {
                            self.lastError = fatalTargetError.localizedDescription
                            self.state = .idle
                        }
                        return
                    }

                    // Resume succeeded! Restart capture using preserved target (never fallback display!)
                    self.captureGeneration &+= 1
                    let generation = self.captureGeneration
                    let target: CaptureTarget
                    switch session.mode {
                    case .extend:
                        guard let displayID = self.virtualDisplay.activeDisplay?.displayID else {
                            throw TransportError.targetDisplayUnavailable(session.displayID ?? 0)
                        }
                        target = .display(id: displayID)
                    case .mirror:
                        guard let displayID = session.displayID else {
                            throw TransportError.targetDisplayUnavailable(0)
                        }
                        target = .display(id: displayID, preservesAspectRatio: true)
                    case .appWindow:
                        guard let windowID = session.windowID ?? self.selectedWindowID else {
                            throw TransportError.protocolError("未找到原共享窗口")
                        }
                        self.selectedWindowID = windowID
                        target = .window(id: windowID) { [weak self] in
                            Task { @MainActor [weak self] in
                                await self?.handleActiveWindowClosed(generation: generation)
                            }
                        }
                    }

                    self.sendQueue.reset()
                    try await self.startCaptureForTarget(
                        target: target,
                        width: session.width,
                        height: session.height,
                        fps: session.fps,
                        codec: session.codec,
                        opID: opID,
                        generation: generation,
                        enableFallbackAudio: (session.mode == .appWindow)
                    )

                    guard !Task.isCancelled, self.connectOperationID == opID else {
                        if self.captureGeneration == generation {
                            await self.stopOwnedCaptureResources(expectedOpID: opID)
                        }
                        return
                    }

                    if let scope = self.activeAudioScope ?? self.resolvedAudioScope(for: session) {
                        await self.restoreAudioAfterHandshake(
                            mode: session.mode,
                            scope: scope,
                            appName: session.windowAppName,
                            advertised: nil,
                            opID: opID,
                            generation: generation
                        )
                        guard !Task.isCancelled, self.connectOperationID == opID else {
                            if self.captureGeneration == generation {
                                await self.stopOwnedCaptureResources(expectedOpID: opID)
                            }
                            return
                        }
                    }

                    self.graceTask = nil
                    self.state = .streaming(session: session)
                    return
                } catch is CancellationError {
                    return
                } catch let err as TransportError {
                    if case .targetDisplayUnavailable = err {
                        self.graceTask = nil
                        self.activeConnectOwnerID = nil
                        await self.teardownPipelineAndTransport(reason: .graceExpired, expectedOpID: opID, expectedDisplayOpID: opID)
                        if self.connectOperationID == opID {
                            self.lastError = err.localizedDescription
                            self.state = .idle
                        }
                        return
                    }
                    // Transient reconnect failure: retry until monotonic deadline
                } catch {
                    // Transient reconnect failure: retry until monotonic deadline
                }

                let postAttemptRemaining = clock.now.duration(to: deadline)
                guard postAttemptRemaining > .zero else { break }
                let sleepStep = min(self.graceTickInterval, postAttemptRemaining)
                try? await Task.sleep(for: sleepStep)
            }

            if !Task.isCancelled && self.connectOperationID == opID {
                self.graceTask = nil
                self.activeConnectOwnerID = nil
                await self.teardownPipelineAndTransport(reason: .graceExpired, expectedOpID: opID, expectedDisplayOpID: opID)
                if self.connectOperationID == opID {
                    self.lastError = "网络中断超过 \(totalSeconds) 秒，已结束投屏"
                    self.state = .idle
                }
            }
        }
    }

    private func validatePreservedReconnectTarget(for session: ActiveCastSession) -> TransportError? {
        switch session.mode {
        case .extend:
            guard virtualDisplay.activeDisplay != nil else {
                return .targetDisplayUnavailable(session.displayID ?? 0)
            }
            return nil
        case .mirror:
            guard let displayID = session.displayID else {
                return .targetDisplayUnavailable(0)
            }
            if virtualDisplay.isHardwareMirrorActive,
               virtualDisplay.activeDisplay?.displayID == displayID {
                return nil
            }
            let currentDisplays = physicalDisplaysProvider()
            physicalDisplays = currentDisplays
            if !currentDisplays.contains(where: { $0.id == displayID }) {
                return .targetDisplayUnavailable(displayID)
            }
            return nil
        case .appWindow:
            return nil
        }
    }

    private func resumeSessionWithTimeout(
        device: DiscoveredDevice,
        sessionID: String,
        sessionToken: String,
        timeout: Duration
    ) async throws -> SessionResumeOK {
        let transportRef = transport
        return try await withThrowingTaskGroup(of: SessionResumeOK.self) { group in
            group.addTask {
                try await transportRef.resumeSession(
                    device: device,
                    sessionID: sessionID,
                    sessionToken: sessionToken
                )
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TransportError.connectionLost
            }
            guard let first = try await group.next() else {
                throw TransportError.connectionLost
            }
            group.cancelAll()
            return first
        }
    }

    private func cancelGraceTask() {
        graceTask?.cancel()
        graceTask = nil
    }

    private func teardownPipelineAndTransport(
        reason: DisconnectReason,
        expectedOpID: UInt64? = nil,
        expectedDisplayOpID: UInt64? = nil
    ) async {
        let teardownCheckEpoch = connectOperationID
        let targetTransportOwner = expectedOpID ?? transportOwnerOpID
        let targetDisplayOwner = expectedDisplayOpID ?? virtualDisplayOwnerOpID

        setCaptureToken(nil)
        captureGeneration &+= 1
        activeSession = nil
        primaryAudioGate.set(false)
        fallbackAudioGate.set(false)
        sendQueue.reset()
        audioCapturer.stopCapture()
        activeAudioScope = nil
        audioShareStatus = .off
        await screenCapturer.stopCapture()
        if let targetOwner = targetTransportOwner, transportOwnerOpID == targetOwner {
            transportOwnerOpID = nil
            await transport.disconnect(reason: reason)
        }
        await destroyOwnedVirtualDisplayAsync(expectedOwner: targetDisplayOwner)
        if connectOperationID == teardownCheckEpoch {
            telemetry = TelemetrySnapshot()
        }
    }

    private func resolvedAudioScope(for session: ActiveCastSession) -> AudioCaptureScope? {
        switch session.mode {
        case .mirror, .extend:
            return .systemGlobal
        case .appWindow:
            let targetWindowID = session.windowID ?? selectedWindowID
            guard let targetWindowID,
                  let window = shareableWindows.first(where: { $0.id == targetWindowID }) else { return nil }
            return .application(pid: window.owningPID)
        }
    }

    private func desiredResolution(
        for plan: CaptureTargetPlan,
        targetDevice: DiscoveredDevice? = nil,
        preferredCodec: VideoCodec? = nil
    ) -> (width: Int, height: Int, fps: Int) {
        let resolvedDevice = targetDevice ?? activeTargetDevice
        let capSpec: DeviceResolutionSpec?
        if let preferredCodec {
            capSpec = resolvedDevice?.resolutionSpec(for: preferredCodec)
        } else {
            capSpec = resolvedDevice?.resolutionSpec
        }
        let maxCapW = capSpec?.width ?? Int.max
        let maxCapH = capSpec?.height ?? Int.max
        func nativeBounds() -> (Int, Int, Int) {
            let target = remoteDisplay == nil ? resolvedDevice?.displayHint : remoteDisplay?.current
            let cap = capSpec ?? .init(width: 1920, height: 1080)
            if let fit = target?.fit(cap: cap) { return (fit.width, fit.height, fit.hz) }
            return (min(cap.width, DisplayTarget.pixelLimit.width), min(cap.height, DisplayTarget.pixelLimit.height), min(60,cap.refreshRateHz))
        }
        let capFps: (Int) -> Int = { desired in
            if let capSpec {
                return max(1, min(desired, capSpec.refreshRateHz))
            }
            return desired
        }

        switch plan.mode {
        case .extend:
            if case .matched(let fit) = plan.extendPreset { return (fit.width, fit.height, fit.hz) }
            let preset = plan.extendPreset.clamped(to: resolvedDevice)
            let desiredW = preset.pixelWidth
            let desiredH = preset.pixelHeight
            let fps = capFps(preset.refreshRateHz)
            if desiredW > maxCapW || desiredH > maxCapH {
                let normalized = Self.normalizedWindowResolution(
                    sourceWidth: desiredW,
                    sourceHeight: desiredH,
                    maxWidth: maxCapW,
                    maxHeight: maxCapH,
                    minWidth: min(320, maxCapW),
                    minHeight: min(240, maxCapH)
                )
                return (normalized.width, normalized.height, fps)
            }
            return (desiredW, desiredH, fps)
        case .mirror:
            let preset = plan.mirrorResolutionPreset.clamped(to: resolvedDevice)
            if preset == .native {
                let (w, h, hz) = nativeBounds()
                // The fixed 16:9 hardware mirror creates a 3840×2160 backing.
                let mirror = plan.mirrorAspectMode == .fit16x9
                let source = physicalDisplays.first { $0.id == plan.mirrorDisplayID } ?? physicalDisplays.first
                let dims = Self.normalizedWindowResolution(
                    sourceWidth: mirror ? 3840 : source?.pixelWidth ?? w,
                    sourceHeight: mirror ? 2160 : source?.pixelHeight ?? h,
                    maxWidth: w, maxHeight: h, minWidth: 2, minHeight: 2)
                return (dims.width, dims.height, hz)
            }
            let maxW = min(preset.maxWidth, maxCapW)
            let maxH = min(preset.maxHeight, maxCapH)
            let fps = capFps(60)
            if plan.mirrorAspectMode == .fit16x9 {
                let normalized = Self.normalizedWindowResolution(
                    sourceWidth: preset.maxWidth,
                    sourceHeight: preset.maxHeight,
                    maxWidth: maxW,
                    maxHeight: maxH,
                    minWidth: min(320, maxW),
                    minHeight: min(240, maxH)
                )
                return (normalized.width, normalized.height, fps)
            }
            let targetDisplayID = plan.mirrorDisplayID
            if let disp = physicalDisplays.first(where: { $0.id == targetDisplayID }) ?? physicalDisplays.first {
                let sourceW = preset == .uhd4K ? disp.pixelWidth : disp.width
                let sourceH = preset == .uhd4K ? disp.pixelHeight : disp.height
                let normalized = Self.normalizedWindowResolution(
                    sourceWidth: sourceW,
                    sourceHeight: sourceH,
                    maxWidth: maxW,
                    maxHeight: maxH,
                    minWidth: min(320, maxW),
                    minHeight: min(240, maxH)
                )
                return (normalized.width, normalized.height, fps)
            }
            let fallback = Self.normalizedWindowResolution(
                sourceWidth: preset.maxWidth,
                sourceHeight: preset.maxHeight,
                maxWidth: maxW,
                maxHeight: maxH,
                minWidth: min(320, maxW),
                minHeight: min(240, maxH)
            )
            return (fallback.width, fallback.height, fps)
        case .appWindow:
            let preset = plan.windowResolutionPreset.clamped(to: resolvedDevice)
            if preset == .native, let window = plan.window {
                let (w, h, hz) = nativeBounds()
                let dims = Self.normalizedWindowResolution(sourceWidth: window.width * 2, sourceHeight: window.height * 2,
                    maxWidth: w, maxHeight: h, minWidth: 2, minHeight: 2)
                return (dims.width, dims.height, hz)
            }
            let maxW = min(preset.maxWidth, maxCapW)
            let maxH = min(preset.maxHeight, maxCapH)
            let fps = capFps(60)
            if let window = plan.window {
                let sourceW = preset == .uhd4K ? window.width * 2 : window.width
                let sourceH = preset == .uhd4K ? window.height * 2 : window.height
                let normalized = Self.normalizedWindowResolution(
                    sourceWidth: sourceW,
                    sourceHeight: sourceH,
                    maxWidth: maxW,
                    maxHeight: maxH,
                    minWidth: min(320, maxW),
                    minHeight: min(240, maxH)
                )
                return (normalized.width, normalized.height, fps)
            }
            let fallback = Self.normalizedWindowResolution(
                sourceWidth: preset.maxWidth,
                sourceHeight: preset.maxHeight,
                maxWidth: maxW,
                maxHeight: maxH,
                minWidth: min(320, maxW),
                minHeight: min(240, maxH)
            )
            return (fallback.width, fallback.height, fps)
        }
    }

    private func requireMirrorDisplayID(preferredID: UInt32? = nil) throws -> UInt32 {
        let displays = physicalDisplaysProvider()
        physicalDisplays = displays
        if let preferredID {
            if displays.contains(where: { $0.id == preferredID }) {
                return preferredID
            }
            throw TransportError.targetDisplayUnavailable(preferredID)
        }
        if let selected = selectedMirrorDisplayID {
            if displays.contains(where: { $0.id == selected }) {
                return selected
            }
            throw TransportError.targetDisplayUnavailable(selected)
        }
        if !hasExplicitMirrorSelection,
           let mainOrFirst = displays.first(where: { $0.isMain })?.id ?? displays.first?.id {
            isAutoSeedingMirrorDisplay = true
            selectedMirrorDisplayID = mainOrFirst
            isAutoSeedingMirrorDisplay = false
            return mainOrFirst
        }
        throw TransportError.targetDisplayUnavailable(0)
    }
}
