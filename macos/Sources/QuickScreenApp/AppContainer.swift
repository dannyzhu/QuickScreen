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

    let updates = SoftwareUpdate()
    let sender: SenderTools
    let receiver = DesktopReceiver()
    var showReceiver = false

    public var selectedDeviceID: String? {
        get { intentCoordinator.selectedDeviceID }
        set {
            intentCoordinator.advanceIntent()
            intentCoordinator.selectedDeviceID = newValue
            if castController.activeTargetDevice == nil, let selectedDevice {
                sender.select(selectedDevice)
            }
        }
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
    private var distributedObservers: [NSObjectProtocol] = []
    private var suspensionReasons: Set<String> = []
    private var offlineProbeTask: Task<Void, Never>?

    public init() {
        let clock = SessionMediaClock()
        let certs = TrustedDeviceCertStore()
        self.sessionClock = clock
        self.certStore = certs
        let favorites = FavoritesStore()
        let discoveryRegistry = DeviceDiscoveryRegistry(favorites: favorites)
        let encoder = EncoderPreferences()
        let controller = CastController(
            virtualDisplay: VirtualDisplayManager(),
            screenCapturer: ScreenCaptureEngine(
                sessionClock: clock, automatic: { encoder.automatic }, fixedFPS: { encoder.fps }
            ),
            audioCapturer: SystemAudioTapEngine(sessionClock: clock),
            transport: RustCoreCastTransport(certStore: certs),
            certStore: certs,
            physicalDisplaysProvider: { PhysicalDisplayEnumerator.activeDisplays() },
            shareableWindowsProvider: { await ShareableWindowEnumerator.activeWindows() },
            sessionClock: clock
        )
        self.sender = SenderTools(controller: controller, certs: certs, encoder: encoder)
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

        controller.onConnected = { [weak self] device in
            favorites.rememberConnection(device)
            self?.sender.connected(device)
        }
        controller.onTargetChanged = { [weak self] active in
            guard let self else { return }
            self.receiver.setSending(active != nil)
            if active == nil {
                self.sender.ended()
                if let target = self.selectedDevice, target.id != self.sender.target?.id {
                    self.sender.select(target)
                }
            }
        }
        receiver.session.endpointChanged = { [weak self] in self?.discovery.excludeReceiver($0) }
        receiver.session.display.onControls = { [weak self] in
            self?.showReceiver = true
            self?.openMainWindow()
        }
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
        guard discovery.accepts(device) else {
            uiAlertMessage = "不能投屏到本机。"
            return
        }
        let token = intentCoordinator.advanceIntent()
        intentCoordinator.selectedDeviceID = device.id
        guard await sender.prepare(device) else {
            if sender.conflict { sender.showDetails = true }
            return
        }
        guard token == intentCoordinator.connectIntentGeneration else { return }
        if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
            openWindowPicker(autoStartCast: true, targetDeviceID: device.id)
            return
        }
        guard await receiver.prepareToSend() else { return }
        guard token == intentCoordinator.connectIntentGeneration else {
            receiver.setSending(castController.activeTargetDevice != nil)
            return
        }
        await intentCoordinator.connect(to: device)
        receiver.setSending(castController.activeTargetDevice != nil)
    }

    public func disconnect() async {
        await intentCoordinator.disconnect()
    }

    public func connectUsingQuickCodeOrAddress(_ input: String, inspectOnly: Bool = false) async {
        uiAlertMessage = nil
        do {
            let selection = try await intentCoordinator.selectUsingQuickCodeOrAddress(input) { [weak self] device in
                guard let self else { return }
                if self.castController.activeTargetDevice == nil {
                    self.sender.inspect(device)
                    self.openMainWindow()
                } else {
                    self.uiAlertMessage = "此设备仅支持诊断，请在本次投屏结束后检测。"
                }
            }
            guard let device = selection else { return }
            if inspectOnly {
                guard castController.activeTargetDevice == nil else { return }
                sender.select(device)
                sender.showDetails = true
            } else {
                await connect(to: device)
            }
        } catch {
            uiAlertMessage = error.localizedDescription
        }
    }

    func openManagement(_ device: DiscoveredDevice) async {
        let endpoint = ResolvedEndpoint(host: device.host, port: device.port, source: .bonjour)
        guard QuickConnectResolver.parseIPv4Octets(device.host) != nil,
              let metadata = await Self.fetchBootstrapMetadata(for: endpoint, webPort: device.webPort),
              let url = metadata.managementURL(for: device),
              discovery.resolveLockedDevice(id: device.id)?.host == device.host,
              NSWorkspace.shared.open(url) else {
            uiAlertMessage = "此设备未开放远程管理，或设备信息已变化。"
            return
        }
    }

    private static func fetchBootstrapMetadata(for endpoint: ResolvedEndpoint, webPort: UInt16? = nil) async -> BootstrapProbeMetadata? {
        if (9970...9973).contains(endpoint.port), webPort == nil,
           let fallback = await fetchBootstrapMetadata(for: endpoint, webPort: endpoint.port + 110),
           fallback.diagnostics_only == true || fallback.web_port == endpoint.port + 110 { return fallback }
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
              http.url == url, (200...299).contains(http.statusCode),
              let parsed = try? JSONDecoder().decode(BootstrapProbeMetadata.self, from: data) else {
            return nil
        }

        return parsed
    }

    public func refreshPermissions() {
        hasScreenRecordingPermission = SystemPermissionHelper.hasScreenCaptureAccess()
    }

    func requestScreenRecording() {
        // Register this signed app with macOS before directing the user to Settings.
        SystemPermissionHelper.requestScreenCaptureAccess()
        refreshPermissions()
        if !hasScreenRecordingPermission {
            SystemPermissionHelper.openScreenRecordingSettings()
        }
    }

    public func applyActivationPolicy() {
        let policy: NSApplication.ActivationPolicy = menuBarOnlyMode ? .accessory : .regular
        NSApp?.setActivationPolicy(policy)
    }

    public func openMainWindow() {
        NSApp?.activate(ignoringOtherApps: true)
        QuickScreenAppDelegate.mainWindow?.makeKeyAndOrderFront(nil)
    }

    private func suspendServices(_ reason: String) async {
        let first = suspensionReasons.isEmpty
        suspensionReasons.insert(reason)
        guard first else { return }
        receiver.sleep()
        sender.cancel()
        await intentCoordinator.handleSystemSleepOrScreenLock()
    }

    private func resumeServices(_ reason: String) {
        guard suspensionReasons.remove(reason) != nil, suspensionReasons.isEmpty else { return }
        receiver.wake()
    }

    private func installSystemLifecycleObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for (reason, pause, resume) in [
            ("system", NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            ("display", NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            ("session", NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ] {
            workspaceObservers.append(center.addObserver(forName: pause, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.suspendServices(reason) }
            })
            workspaceObservers.append(center.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resumeServices(reason) }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            distributedObservers.append(distributed.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    if locked { await self?.suspendServices("lock") }
                    else { self?.resumeServices("lock") }
                }
            })
        }
    }

    private func startOfflineFavoritesProbeLoop() {
        offlineProbeTask?.cancel()
        offlineProbeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.probeOfflineFavoritesOnce()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func probeOfflineFavoritesOnce() async {
        let probedIDsSnapshot = Array(discovery.unicastProbedIDs)
        await discovery.probeMissing(activeID: castController.activeTargetDevice?.id) { record in
            let endpoint = ResolvedEndpoint(host: record.host, port: record.port, source: .directAddress)
            return await Self.fetchBootstrapMetadata(for: endpoint, webPort: record.webPort)
        }
        for id in probedIDsSnapshot {
            if Task.isCancelled { return }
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
                let idMatches = (!id.isEmpty && trimmedParsedID == id)
                if idMatches && parsed.diagnostics_only != true {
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
        for distributedObserver in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
    }
}
