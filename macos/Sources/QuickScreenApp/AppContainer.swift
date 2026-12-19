import AppKit
import CoreBridge
import Foundation
import Observation
import QuickScreenKit
import QuickScreenSystem

@MainActor
@Observable
public final class AppContainer {
    public let discovery: DeviceDiscoveryRegistry
    public let certStore: TrustedDeviceCertStore
    public let sessionClock: SessionMediaClock
    public let castController: CastController
    public let intentCoordinator: ConnectIntentCoordinator

    public var selectedDeviceID: String? {
        get { intentCoordinator.selectedDeviceID }
        set { intentCoordinator.selectedDeviceID = newValue }
    }
    public var showQuickConnectSheet: Bool = false
    public var showWindowPickerSheet: Bool = false
    public var autoStartCastAfterWindowSelection: Bool = false
    public var windowPickerSwitchActiveSession: Bool = false
    public var windowPickerLockedDeviceID: String?
    public var uiAlertMessage: String?
    public var hasScreenRecordingPermission: Bool = SystemPermissionHelper.hasScreenCaptureAccess()
    public var menuBarOnlyMode: Bool {
        didSet {
            UserDefaults.standard.set(menuBarOnlyMode, forKey: "QuickScreen.menuBarOnlyMode")
            applyActivationPolicy()
        }
    }

    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private var offlineProbeTask: Task<Void, Never>?

    public init() {
        let clock = SessionMediaClock()
        let certs = TrustedDeviceCertStore()
        self.sessionClock = clock
        self.certStore = certs
        let discoveryRegistry = DeviceDiscoveryRegistry()
        let controller = CastController(
            virtualDisplay: VirtualDisplayManager(),
            screenCapturer: ScreenCaptureEngine(sessionClock: clock),
            audioCapturer: SystemAudioTapEngine(sessionClock: clock),
            transport: RustCoreCastTransport(certStore: certs),
            certStore: certs,
            physicalDisplaysProvider: { PhysicalDisplayEnumerator.activeDisplays() },
            shareableWindowsProvider: { await ShareableWindowEnumerator.activeWindows() },
            sessionClock: clock
        )
        self.discovery = discoveryRegistry
        self.castController = controller
        self.intentCoordinator = ConnectIntentCoordinator(
            discovery: discoveryRegistry,
            castController: controller,
            probeBootstrap: { endpoint in
                await Self.fetchBootstrapMetadata(for: endpoint)
            }
        )
        self.menuBarOnlyMode = UserDefaults.standard.bool(forKey: "QuickScreen.menuBarOnlyMode")

        installSystemLifecycleObservers()
        discovery.startBonjourScan()
        startOfflineFavoritesProbeLoop()
    }

    /// Resolves ONLY the explicitly selected device ID.
    /// NEVER silently falls back to `discovery.devices.first` if the chosen TV goes offline!
    public var selectedDevice: DiscoveredDevice? {
        discovery.resolveLockedDevice(id: selectedDeviceID)
    }

    public var isSelectedDeviceOffline: Bool {
        selectedDeviceID != nil && selectedDevice == nil
    }

    public func openWindowPicker(
        autoStartCast: Bool = false,
        targetDeviceID: String? = nil,
        switchActiveSession: Bool = false
    ) {
        uiAlertMessage = nil
        if autoStartCast {
            intentCoordinator.advanceIntent()
        }
        autoStartCastAfterWindowSelection = autoStartCast
        windowPickerSwitchActiveSession = switchActiveSession
        windowPickerLockedDeviceID = targetDeviceID ?? selectedDeviceID
        showWindowPickerSheet = true
        Task {
            await castController.refreshShareableWindows()
        }
    }

    public func connect(to device: DiscoveredDevice) async {
        uiAlertMessage = nil
        await intentCoordinator.connect(to: device)
    }

    public func disconnect() async {
        await intentCoordinator.disconnect()
    }

    public func connectUsingQuickCodeOrAddress(_ input: String) async {
        uiAlertMessage = nil
        do {
            _ = try await intentCoordinator.connectUsingQuickCodeOrAddress(input) { [weak self] device in
                self?.openWindowPicker(autoStartCast: true, targetDeviceID: device.id)
            }
        } catch {
            uiAlertMessage = error.localizedDescription
        }
    }

    private static func fetchBootstrapMetadata(for endpoint: ResolvedEndpoint, webPort: UInt16? = nil) async -> BootstrapProbeMetadata? {
        guard let url = URL(string: "http://\(endpoint.host):\(webPort ?? 9980)/api/v1/bootstrap") else {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 0.7
        config.timeoutIntervalForResource = 0.7
        config.waitsForConnectivity = false

        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.timeoutInterval = 0.7
        request.cachePolicy = .reloadIgnoringLocalCacheData

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(BootstrapProbeMetadata.self, from: data) else {
            return nil
        }

        return parsed
    }

    public func refreshPermissions() {
        hasScreenRecordingPermission = SystemPermissionHelper.hasScreenCaptureAccess()
    }

    public func applyActivationPolicy() {
        let policy: NSApplication.ActivationPolicy = menuBarOnlyMode ? .accessory : .regular
        NSApp?.setActivationPolicy(policy)
    }

    public func openMainWindow() {
        NSApp?.activate(ignoringOtherApps: true)
        if let window = NSApp?.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "QuickScreen" }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func installSystemLifecycleObservers() {
        let sleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.intentCoordinator.handleSystemSleepOrScreenLock()
            }
        }
        workspaceObservers.append(sleepObs)

        let screenSleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.intentCoordinator.handleSystemSleepOrScreenLock()
            }
        }
        workspaceObservers.append(screenSleepObs)

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.intentCoordinator.handleSystemSleepOrScreenLock()
            }
        }
    }

    private func startOfflineFavoritesProbeLoop() {
        offlineProbeTask?.cancel()
        offlineProbeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.probeOfflineFavoritesOnce()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func probeOfflineFavoritesOnce() async {
        var freshlyProbedIDs: Set<String> = []

        let offlineSnapshot = discovery.offlineFavorites
        for fav in offlineSnapshot {
            if Task.isCancelled { return }
            if discovery.resolveLockedDevice(id: fav.id) != nil {
                continue
            }
            let endpoint = ResolvedEndpoint(host: fav.host, port: fav.port, source: .directAddress)
            guard let parsed = await Self.fetchBootstrapMetadata(for: endpoint, webPort: fav.webPort) else {
                continue
            }
            if Task.isCancelled { return }
            let trimmedParsedID = parsed.device_id?.trimmingCharacters(in: .whitespacesAndNewlines)
            let idMatches = (trimmedParsedID == nil || trimmedParsedID!.isEmpty || trimmedParsedID == fav.id)
            guard idMatches else {
                continue
            }
            if !discovery.hasActiveBonjourService(forDeviceID: fav.id) {
                let probed = BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: parsed, record: fav)
                discovery.upsertUnicastProbedDevice(probed)
                freshlyProbedIDs.insert(probed.id)
            }
        }

        let probedIDsSnapshot = Array(discovery.unicastProbedIDs)
        for id in probedIDsSnapshot {
            if Task.isCancelled { return }
            if freshlyProbedIDs.contains(id) {
                continue
            }
            guard !discovery.hasActiveBonjourService(forDeviceID: id),
                  castController.activeTargetDevice?.id != id,
                  let dev = discovery.resolveLockedDevice(id: id) else {
                continue
            }
            let endpoint = ResolvedEndpoint(host: dev.host, port: dev.port, source: .directAddress)
            let parsed = await Self.fetchBootstrapMetadata(for: endpoint, webPort: dev.webPort)
            if Task.isCancelled { return }
            guard !discovery.hasActiveBonjourService(forDeviceID: id),
                  castController.activeTargetDevice?.id != id else {
                continue
            }
            if let parsed {
                let trimmedParsedID = parsed.device_id?.trimmingCharacters(in: .whitespacesAndNewlines)
                let idMatches = (trimmedParsedID == nil || trimmedParsedID!.isEmpty || trimmedParsedID == id)
                if idMatches {
                    let record = FavoriteDeviceRecord(
                        id: dev.id,
                        roomName: dev.roomName,
                        organizationName: dev.organizationName,
                        host: dev.host,
                        port: dev.port,
                        webPort: dev.webPort,
                        maxResolution: dev.maxResolution,
                        codecCapabilities: dev.codecCapabilities
                    )
                    let refreshed = BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: parsed, record: record)
                    discovery.upsertUnicastProbedDevice(refreshed)
                } else {
                    discovery.removeUnicastProbedDevice(deviceID: id)
                }
            } else {
                discovery.removeUnicastProbedDevice(deviceID: id)
            }
        }
    }

    isolated deinit {
        offlineProbeTask?.cancel()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
    }
}
