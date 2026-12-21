import Foundation
import Network
import Observation
import QuickScreenKit

/// CaptureEncoder reads these values from its sample queue, including during a live adjustment.
public final class EncoderPreferences: @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var fixed = 0
    private var reduce = false
    public var fps: Int { lock.withLock { fixed } }
    public var automatic: Bool { lock.withLock { reduce } }

    func set(fps: Int, automatic: Bool) {
        lock.withLock {
            fixed = fps
            reduce = automatic
        }
    }
}

@MainActor @Observable
public final class SenderTools {
    private let controller: CastController
    private let certs: TrustedDeviceCertStore
    private let encoder: EncoderPreferences
    private let preferences: DevicePreferences
    typealias Check = @Sendable (DiscoveredDevice, Bool, String, String) async throws -> QualityReport
    private let performCheck: Check
    private var defaults: CastPreferences
    private var identity: DevicePreferenceIdentity?
    public private(set) var saved: DevicePreferenceRecord?
    public private(set) var target: DiscoveredDevice?
    public private(set) var diagnosticEndpoint: DiscoveredDevice?
    public private(set) var report: QualityReport?
    public private(set) var running = false
    public private(set) var full = false
    public private(set) var message: String?
    public private(set) var notice: String?
    public private(set) var conflict = false
    private var needsReview = false
    private var checkedAt: ContinuousClock.Instant?
    @ObservationIgnored private(set) var check: Task<Void, Never>?
    @ObservationIgnored private var expiration: Task<Void, Never>?
    @ObservationIgnored private let monitor: NWPathMonitor?
    @ObservationIgnored private var hasInitialPath = false

    public var selectedFields = Set(CastPreferences.Field.allCases)
    public var showDetails = false
    public var fixedFPS: Int { didSet { updateEncoder() } }
    public var automatic: Bool { didSet { updateEncoder() } }

    public convenience init(controller: CastController, certs: TrustedDeviceCertStore, encoder: EncoderPreferences) {
        self.init(controller: controller, certs: certs, encoder: encoder, preferences: DevicePreferences(),
                  monitor: NWPathMonitor(), performCheck: QualityBridge.check)
    }

    init(controller: CastController, certs: TrustedDeviceCertStore, encoder: EncoderPreferences,
         preferences: DevicePreferences, monitor: NWPathMonitor? = nil, performCheck: @escaping Check) {
        self.preferences = preferences
        controller.screenPreferences = preferences
        self.performCheck = performCheck
        self.monitor = monitor
        self.controller = controller
        self.certs = certs
        self.encoder = encoder
        var base = preferences.defaults ?? CastPreferences()
        if preferences.defaults == nil {
            base.fixedFPS = UserDefaults.standard.integer(forKey: "softwareFixedFPS")
            base.automatic = UserDefaults.standard.bool(forKey: "autoReduceResolution")
        }
        defaults = base
        fixedFPS = base.fixedFPS
        automatic = base.automatic
        base.apply(to: controller)
        encoder.set(fps: fixedFPS, automatic: automatic)
        if preferences.recovered { notice = "设备偏好文件受损，已回退到可读取的设置。" }
        monitor?.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.hasInitialPath { self.invalidate() }
                self.hasInitialPath = true
            }
        }
        monitor?.start(queue: DispatchQueue(label: "QuickScreen.path.monitor"))
    }

    isolated deinit {
        monitor?.cancel()
        check?.cancel()
        expiration?.cancel()
    }

    private func updateEncoder() {
        encoder.set(fps: fixedFPS, automatic: automatic)
        if target == nil {
            UserDefaults.standard.set(fixedFPS, forKey: "softwareFixedFPS")
            UserDefaults.standard.set(automatic, forKey: "autoReduceResolution")
        }
    }

    public var current: CastPreferences {
        CastPreferences(controller: controller, fixedFPS: fixedFPS, automatic: automatic)
    }

    public var canSave: Bool { diagnosticEndpoint == nil && identity != nil && controller.activeTargetDevice == nil }
    public var resolved: CastPreferences { saved?.resolved(over: defaults) ?? defaults }

    public var suggested: CastPreferences? {
        guard diagnosticEndpoint == nil, let target, let report, !report.identityMismatch,
              report.suggestedHeight != nil || report.suggestedFps != nil else { return nil }
        return current.suggested(height: report.suggestedHeight, fps: report.suggestedFps, for: target)
    }

    private func apply(_ values: CastPreferences, resetWindow: Bool = false) {
        guard let target else { return }
        let available = values.clamped(to: target)
        let activePreset: CastPreferences.Field = switch values.mode {
        case .extend: .extended
        case .mirror: .mirror
        case .appWindow: .window
        }
        conflict = !values.automatic && values.overriding([activePreset], with: available) != values
        available.apply(to: controller)
        if resetWindow { controller.selectedWindowID = nil }
        fixedFPS = available.fixedFPS
        automatic = available.automatic
    }

    private func load(_ newIdentity: DevicePreferenceIdentity?) {
        identity = newIdentity
        saved = identity.flatMap(preferences.record)
        selectedFields = saved?.fields ?? Set(CastPreferences.Field.allCases)
    }

    public func inspect(_ device: DiscoveredDevice) {
        diagnosticEndpoint = device
        showDetails = true
        run()
    }

    public func finishInspection() {
        guard diagnosticEndpoint != nil else { return }
        cancel()
        diagnosticEndpoint = nil
    }

    public func select(_ device: DiscoveredDevice, probe: Bool = true) {
        finishInspection()
        if let target, target.id == device.id, target.host == device.host, target.port == device.port {
            refreshTarget(device)
            if probe, !running, !fresh { run() }
            return
        }
        cancel()
        if target == nil { defaults = current }
        target = device
        controller.resetDesktopOptions()
        needsReview = false
        notice = preferences.recovered ? "设备偏好文件受损，已回退到可读取的设置。" : nil
        load(nil)
        apply(defaults, resetWindow: true)
        if probe { run() }
    }

    public func refreshTarget(_ device: DiscoveredDevice?) {
        guard diagnosticEndpoint == nil, let old = target, controller.activeTargetDevice == nil else { return }
        guard let device else {
            cancel()
            load(nil)
            apply(defaults, resetWindow: true)
            target = nil
            showDetails = false
            return
        }
        guard old.id == device.id else { return }
        if old.host != device.host || old.port != device.port {
            select(device)
            return
        }
        target = device
        if old.maxResolution != device.maxResolution || old.supportedCodecs != device.supportedCodecs ||
           old.codecCapabilities != device.codecCapabilities || old.appVersion != device.appVersion ||
           old.isBusy != device.isBusy || old.requiresPin != device.requiresPin {
            invalidate()
            apply(current)
            run()
        }
    }

    private var fresh: Bool {
        if let checkedAt { return checkedAt.duration(to: .now) < .seconds(30) }
        return false
    }

    public func cancel() {
        check?.cancel()
        check = nil
        expiration?.cancel()
        expiration = nil
        checkedAt = nil
        running = false
        report = nil
        message = nil
    }

    public func invalidate() {
        guard running || report != nil else { return }
        cancel()
        message = "环境已变化，请重新检测"
    }

    public func run(full: Bool = false, pin: String = "") {
        guard let target = diagnosticEndpoint ?? target, controller.activeTargetDevice == nil else { return }
        guard !full || (!target.isBusy && report?.canTest == true && report?.reachable == true) else { return }
        // The full check (including PIN proof) must reach the same TLS peer as the quick check.
        let pinned = certs.expectedFingerprint(forDeviceID: target.id)
        let fingerprint = pinned ?? (full ? report?.verifiedFingerprint : nil)
        cancel()
        self.full = full
        running = true
        let initial = current
        let performCheck = self.performCheck
        check = Task { [weak self] in
            do {
                let result = try await performCheck(target, full, pin, fingerprint ?? "")
                guard let self, !Task.isCancelled else { return }
                self.running = false
                self.report = result
                self.checkedAt = .now
                self.reconcileIdentity(result, expected: fingerprint, initial: initial)
                self.expiration = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    self?.invalidate()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.running = false
                if self.diagnosticEndpoint == nil && !full && self.identity != nil {
                    self.load(nil)
                    self.apply(self.defaults, resetWindow: true)
                }
                self.message = "检测失败，请检查目标状态并重试。"
            }
        }
    }

    private func reconcileIdentity(_ result: QualityReport, expected: String?, initial: CastPreferences) {
        guard diagnosticEndpoint == nil, let target else { return }
        guard !result.identityMismatch, result.reachable, let verified = result.verifiedFingerprint,
              expected == nil || verified.lowercased() == expected?.lowercased() else {
            if result.identityMismatch || (!full && identity != nil) {
                load(nil)
                apply(defaults, resetWindow: true)
                needsReview = true
                notice = "身份未确认，暂停使用此设备偏好。请重新检测。"
            }
            return
        }

        needsReview = false
        let key = DevicePreferenceIdentity(target, verifiedFingerprint: verified)
        guard identity != key else { return }
        let replaced = identity != nil
        load(key)
        if replaced { apply(defaults, resetWindow: true) }
        guard saved?.enabled == true else { return }
        // Preserve edits made while waiting for the remote identity.
        let edits = Set(CastPreferences.Field.allCases.filter {
            initial.overriding([$0], with: current) != initial
        })
        apply(resolved.overriding(edits, with: current))
    }

    public func connected(_ device: DiscoveredDevice) {
        guard device.id == target?.id else { return }
        load(DevicePreferenceIdentity(device, verifiedFingerprint: certs.expectedFingerprint(forDeviceID: device.id)))
    }

    public func ended() {
        controller.resetDesktopOptions()
        guard target != nil else { return }
        apply(resolved, resetWindow: true)
        notice = nil
    }

    public func prepare(_ device: DiscoveredDevice) async -> Bool {
        let intent = current
        let wasImplicit = target == nil
        let window = controller.selectedWindowID
        select(device, probe: false)
        if wasImplicit { controller.selectedWindowID = window }
        if full && running { cancel() }
        if preferences.hasEnabledPreference(for: device.id), controller.activeTargetDevice == nil {
            if !running && !fresh { run() }
            let pending = check
            await pending?.value
            if pending?.isCancelled == true { return false }
        }
        guard target?.id == device.id, target?.host == device.host, target?.port == device.port,
              !Task.isCancelled else { return false }
        // The mode and audio route visible when the user clicked must match what starts.
        if intent.mode != current.mode || intent.audio != current.audio || intent.dualAudio != current.dualAudio {
            notice = "已载入不同的投屏模式或声音设置，请确认后再次点击投屏。"
            showDetails = true
            return false
        }
        if needsReview {
            needsReview = false
            showDetails = true
            return false
        }
        cancel()
        return !conflict
    }

    public func acceptAvailable() { conflict = false }

    public func useRecommendation(save: Bool) {
        guard let suggested, controller.activeTargetDevice == nil else { return }
        if save {
            let changes = Set(CastPreferences.Field.allCases.filter {
                current.overriding([$0], with: suggested) != current
            })
            guard !changes.isEmpty else { return }
            let fields = (saved?.enabled == true ? saved?.fields ?? [] : []).union(changes)
            guard persist(resolved.overriding(changes, with: suggested), fields: fields) else { return }
        }
        apply(suggested)
        report = nil
        checkedAt = nil
        if !save { notice = "已仅为本次投屏应用建议。" }
    }

    @discardableResult
    private func change(_ action: () throws -> Void, success: String) -> Bool {
        do {
            try action()
            load(identity)
            notice = success
            return true
        } catch {
            notice = "无法写入设置，已保留原配置。请检查磁盘空间和权限。"
            return false
        }
    }

    @discardableResult
    private func persist(_ values: CastPreferences, fields: Set<CastPreferences.Field>) -> Bool {
        guard let identity, canSave, !fields.isEmpty else { return false }
        return change({ try preferences.save(values, fields: fields, for: identity) }, success: "已保存到此设备。")
    }

    public func save() { persist(current, fields: selectedFields) }

    public func saveDefaults() {
        guard controller.activeTargetDevice == nil, diagnosticEndpoint == nil else { return }
        change({
            try preferences.saveDefaults(current)
            defaults = current
        }, success: "已更新全局默认，未覆盖的字段将使用新值。")
    }

    public func setEnabled(_ enabled: Bool?) {
        guard let identity, canSave else { return }
        guard change({
            if let enabled { try preferences.setEnabled(enabled, for: identity) }
            else { try preferences.clear(identity) }
        }, success: enabled == nil ? "已清除该设备偏好。" : "已更新记忆状态。") else { return }
        apply(resolved, resetWindow: true)
    }
}
