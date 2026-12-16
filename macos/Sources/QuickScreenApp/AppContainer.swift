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

    public var selectedDeviceID: String?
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

    public init() {
        let clock = SessionMediaClock()
        let certs = TrustedDeviceCertStore()
        self.sessionClock = clock
        self.certStore = certs
        self.discovery = DeviceDiscoveryRegistry()
        self.castController = CastController(
            virtualDisplay: VirtualDisplayManager(),
            screenCapturer: ScreenCaptureEngine(sessionClock: clock),
            audioCapturer: SystemAudioTapEngine(sessionClock: clock),
            transport: RustCoreCastTransport(certStore: certs),
            certStore: certs,
            physicalDisplaysProvider: { PhysicalDisplayEnumerator.activeDisplays() },
            shareableWindowsProvider: { await ShareableWindowEnumerator.activeWindows() },
            sessionClock: clock
        )
        self.menuBarOnlyMode = UserDefaults.standard.bool(forKey: "QuickScreen.menuBarOnlyMode")

        installSystemLifecycleObservers()
        discovery.startBonjourScan()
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
        autoStartCastAfterWindowSelection = autoStartCast
        windowPickerSwitchActiveSession = switchActiveSession
        windowPickerLockedDeviceID = targetDeviceID ?? selectedDeviceID
        showWindowPickerSheet = true
        Task {
            await castController.refreshShareableWindows()
        }
    }

    public func connectUsingQuickCodeOrAddress(_ input: String) async {
        uiAlertMessage = nil
        do {
            let endpoint = try QuickConnectResolver.resolve(input)
            let device = DiscoveredDevice.manual(from: endpoint)
            discovery.upsertManualDevice(device)
            selectedDeviceID = device.id
            if castController.selectedMode == .appWindow && castController.selectedWindow == nil {
                openWindowPicker(autoStartCast: true, targetDeviceID: device.id)
            } else {
                await castController.connect(to: device)
            }
        } catch {
            uiAlertMessage = error.localizedDescription
        }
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
                await self?.castController.handleSystemSleepOrScreenLock()
            }
        }
        workspaceObservers.append(sleepObs)

        let screenSleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.castController.handleSystemSleepOrScreenLock()
            }
        }
        workspaceObservers.append(screenSleepObs)

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.castController.handleSystemSleepOrScreenLock()
            }
        }
    }

    isolated deinit {
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
    }
}
