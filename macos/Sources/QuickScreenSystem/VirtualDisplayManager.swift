import CoreGraphics
import Foundation
import ObjectiveC.runtime
import QuickScreenKit

public struct VirtualDisplayModeSpec: Sendable, Equatable {
    public let width: UInt
    public let height: UInt
    public let refreshRate: Double

    public init(width: UInt, height: UInt, refreshRate: Double) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
    }
}

public struct VirtualDisplaySettingsSpec: Sendable, Equatable {
    public let hiDPI: Bool
    public let modes: [VirtualDisplayModeSpec]
    public let targetLogicalWidth: UInt
    public let targetLogicalHeight: UInt
    public let targetBackingWidth: UInt
    public let targetBackingHeight: UInt

    public init(
        hiDPI: Bool,
        modes: [VirtualDisplayModeSpec],
        targetLogicalWidth: UInt,
        targetLogicalHeight: UInt,
        targetBackingWidth: UInt,
        targetBackingHeight: UInt
    ) {
        self.hiDPI = hiDPI
        self.modes = modes
        self.targetLogicalWidth = targetLogicalWidth
        self.targetLogicalHeight = targetLogicalHeight
        self.targetBackingWidth = targetBackingWidth
        self.targetBackingHeight = targetBackingHeight
    }

    public init(hiDPI: Bool, modes: [VirtualDisplayModeSpec]) {
        self.hiDPI = hiDPI
        self.modes = modes
        if hiDPI, modes.count >= 2 {
            let backing = modes.max(by: { $0.width * $0.height < $1.width * $1.height }) ?? modes[0]
            let logical = modes.min(by: { $0.width * $0.height < $1.width * $1.height }) ?? modes[0]
            self.targetLogicalWidth = logical.width
            self.targetLogicalHeight = logical.height
            self.targetBackingWidth = backing.width
            self.targetBackingHeight = backing.height
        } else if let first = modes.first {
            self.targetLogicalWidth = first.width
            self.targetLogicalHeight = first.height
            self.targetBackingWidth = hiDPI ? first.width * 2 : first.width
            self.targetBackingHeight = hiDPI ? first.height * 2 : first.height
        } else {
            self.targetLogicalWidth = 1920
            self.targetLogicalHeight = 1080
            self.targetBackingWidth = 1920
            self.targetBackingHeight = 1080
        }
    }
}

public struct VirtualDisplayConfiguration: Sendable, Equatable {
    public let name: String
    public let deviceID: String
    public let vendorID: UInt32
    public let productID: UInt32
    public let serialNumber: UInt32
    public let maxPixelsWide: UInt
    public let maxPixelsHigh: UInt
    public let sizeInMillimeters: CGSize
    public let settings: VirtualDisplaySettingsSpec

    public static let defaultVendorID: UInt32 = 0x5153 // "QS"
    public static let defaultProductID: UInt32 = 0x1001
    public static let defaultSizeInMillimeters = CGSize(width: 600, height: 338)

    public init(
        name: String,
        deviceID: String,
        vendorID: UInt32 = defaultVendorID,
        productID: UInt32 = defaultProductID,
        serialNumber: UInt32,
        maxPixelsWide: UInt,
        maxPixelsHigh: UInt,
        sizeInMillimeters: CGSize = defaultSizeInMillimeters,
        settings: VirtualDisplaySettingsSpec
    ) {
        self.name = name
        self.deviceID = deviceID
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.maxPixelsWide = maxPixelsWide
        self.maxPixelsHigh = maxPixelsHigh
        self.sizeInMillimeters = sizeInMillimeters
        self.settings = settings
    }

    /// Deterministic FNV-1a 32-bit hash of the TV's persistent device_id so macOS WindowServer
    /// remembers the user's preferred left/right/above arrangement for each TV.
    public static func serialNumber(forDeviceID deviceID: String) -> UInt32 {
        var hash: UInt32 = 2166136261
        for byte in deviceID.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16777619
        }
        return hash == 0 ? 1 : hash
    }

    public static func settings(for preset: VirtualDisplayPreset) -> VirtualDisplaySettingsSpec {
        let rate = Double(preset.refreshRateHz)
        switch preset {
        case .matched(let fit):
            let backing = VirtualDisplayModeSpec(width: UInt(preset.backingPixelWidth),
                                                 height: UInt(preset.backingPixelHeight), refreshRate: rate)
            let logical = VirtualDisplayModeSpec(width: UInt(fit.logicalWidth), height: UInt(fit.logicalHeight), refreshRate: rate)
            return VirtualDisplaySettingsSpec(hiDPI: preset.isHiDPI,
                modes: preset.isHiDPI ? [backing, logical] : [logical],
                targetLogicalWidth: logical.width, targetLogicalHeight: logical.height,
                targetBackingWidth: backing.width, targetBackingHeight: backing.height)
        case .hd1080p60:
            return VirtualDisplaySettingsSpec(
                hiDPI: false,
                modes: [VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: rate)],
                targetLogicalWidth: 1920,
                targetLogicalHeight: 1080,
                targetBackingWidth: 1920,
                targetBackingHeight: 1080
            )
        case .uhd4K60:
            return VirtualDisplaySettingsSpec(
                hiDPI: false,
                modes: [VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: rate)],
                targetLogicalWidth: 3840,
                targetLogicalHeight: 2160,
                targetBackingWidth: 3840,
                targetBackingHeight: 2160
            )
        case .uhd4KHiDPI:
            return VirtualDisplaySettingsSpec(
                hiDPI: true,
                modes: [
                    VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: rate),
                    VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: rate)
                ],
                targetLogicalWidth: 1920,
                targetLogicalHeight: 1080,
                targetBackingWidth: 3840,
                targetBackingHeight: 2160
            )
        case .uhd4K2KHiDPI:
            return VirtualDisplaySettingsSpec(
                hiDPI: true,
                modes: [
                    VirtualDisplayModeSpec(width: 5120, height: 2880, refreshRate: rate),
                    VirtualDisplayModeSpec(width: 2560, height: 1440, refreshRate: rate)
                ],
                targetLogicalWidth: 2560,
                targetLogicalHeight: 1440,
                targetBackingWidth: 5120,
                targetBackingHeight: 2880
            )
        }
    }

    public static func make(deviceID: String, name: String, preset: VirtualDisplayPreset) -> VirtualDisplayConfiguration {
        let maxW = UInt(preset.backingPixelWidth)
        let maxH = UInt(preset.backingPixelHeight)
        return VirtualDisplayConfiguration(
            name: "QuickScreen · \(name)",
            deviceID: deviceID,
            serialNumber: serialNumber(forDeviceID: deviceID),
            maxPixelsWide: maxW,
            maxPixelsHigh: maxH,
            sizeInMillimeters: preset.pixelWidth * 9 == preset.pixelHeight * 16 ? defaultSizeInMillimeters :
                CGSize(width: 600, height: 600 * CGFloat(preset.pixelHeight) / CGFloat(preset.pixelWidth)),
            settings: settings(for: preset)
        )
    }

    public static func makeMirror16x9(deviceID: String, name: String) -> VirtualDisplayConfiguration {
        VirtualDisplayConfiguration(
            name: "QuickScreen · \(name)",
            deviceID: deviceID,
            serialNumber: serialNumber(forDeviceID: "mirror16x9-hidpi:\(deviceID)"),
            maxPixelsWide: 3840,
            maxPixelsHigh: 2160,
            sizeInMillimeters: defaultSizeInMillimeters,
            settings: settings(for: .uhd4KHiDPI)
        )
    }
}

public enum VirtualDisplayError: Error, Sendable, Equatable, LocalizedError {
    case runtimeClassesUnavailable
    case creationFailed
    case applySettingsFailed
    case noActiveDisplay
    case mirrorConfigurationFailed

    public var errorDescription: String? {
        switch self {
        case .runtimeClassesUnavailable:
            return "当前 macOS 版本不支持 CoreGraphics 虚拟显示器（CGVirtualDisplay 不可用）。"
        case .creationFailed:
            return "创建虚拟显示器失败，请重试或改用其他投屏模式。"
        case .applySettingsFailed:
            return "系统未能启用所选虚拟显示模式。请恢复原分辨率，或尝试较低分辨率和其他桌面缩放。"
        case .noActiveDisplay:
            return "当前没有可更新的虚拟显示器。"
        case .mirrorConfigurationFailed:
            return "无法确认 Mac 显示器已切换为 16:9 镜像比例，已恢复原屏配置，请重试或使用「保持原屏比例」。"
        }
    }
}

public final class VirtualDisplayInstance: @unchecked Sendable {
    public let displayID: UInt32
    private let applySettingsImpl: (VirtualDisplaySettingsSpec) -> Bool
    private let destroyImpl: () -> Void
    private var isDestroyed = false
    private let lock = NSLock()

    public init(
        displayID: UInt32,
        applySettings: @escaping (VirtualDisplaySettingsSpec) -> Bool,
        destroy: @escaping () -> Void
    ) {
        self.displayID = displayID
        self.applySettingsImpl = applySettings
        self.destroyImpl = destroy
    }

    public func applySettings(_ settings: VirtualDisplaySettingsSpec) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isDestroyed else { return false }
        return applySettingsImpl(settings)
    }

    public func destroy() {
        lock.lock()
        guard !isDestroyed else {
            lock.unlock()
            return
        }
        isDestroyed = true
        lock.unlock()
        destroyImpl()
    }

    deinit {
        destroy()
    }
}

public protocol VirtualDisplayRuntime: Sendable {
    func createDisplay(configuration: VirtualDisplayConfiguration) throws -> VirtualDisplayInstance
}

private final class DisplayBox: @unchecked Sendable {
    var object: NSObject?

    init(_ object: NSObject) {
        self.object = object
    }
}

/// Real macOS 14.2+ CoreGraphics dynamic Objective-C runtime bridge for
/// `CGVirtualDisplayDescriptor`, `CGVirtualDisplay`, `CGVirtualDisplaySettings`, and `CGVirtualDisplayMode`.
public final class CoreGraphicsVirtualDisplayRuntime: VirtualDisplayRuntime, @unchecked Sendable {
    public init() {}

    public static func isSupportedOnCurrentHost() -> Bool {
        NSClassFromString("CGVirtualDisplayDescriptor") != nil &&
        NSClassFromString("CGVirtualDisplay") != nil &&
        NSClassFromString("CGVirtualDisplaySettings") != nil &&
        NSClassFromString("CGVirtualDisplayMode") != nil
    }

    public func createDisplay(configuration: VirtualDisplayConfiguration) throws -> VirtualDisplayInstance {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            throw VirtualDisplayError.runtimeClassesUnavailable
        }

        func makeDescriptor(serialNumber: UInt32) -> NSObject {
            let descriptor = descriptorClass.init()
            descriptor.setValue(configuration.name, forKey: "name")
            descriptor.setValue(
                NSNumber(value: max(UInt32(7680), UInt32(clamping: configuration.maxPixelsWide))),
                forKey: "maxPixelsWide"
            )
            descriptor.setValue(
                NSNumber(value: max(UInt32(7680), UInt32(clamping: configuration.maxPixelsHigh))),
                forKey: "maxPixelsHigh"
            )
            descriptor.setValue(NSValue(size: configuration.sizeInMillimeters), forKey: "sizeInMillimeters")
            descriptor.setValue(NSNumber(value: configuration.vendorID), forKey: "vendorID")
            descriptor.setValue(NSNumber(value: configuration.productID), forKey: "productID")
            descriptor.setValue(NSNumber(value: serialNumber), forKey: "serialNum")
            if descriptor.responds(to: sel_registerName("setSerialNumber:")) {
                descriptor.setValue(NSNumber(value: serialNumber), forKey: "serialNumber")
            }
            let queue = DispatchQueue(label: "com.quickscreen.virtualdisplay.\(serialNumber)")
            descriptor.setValue(queue, forKey: "queue")
            return descriptor
        }

        var candidateDisplay = Self.instantiateDisplay(
            displayClass: displayClass,
            descriptor: makeDescriptor(serialNumber: configuration.serialNumber)
        )
        if candidateDisplay == nil {
            Thread.sleep(forTimeInterval: 0.03)
            candidateDisplay = Self.instantiateDisplay(
                displayClass: displayClass,
                descriptor: makeDescriptor(serialNumber: configuration.serialNumber)
            )
        }
        if candidateDisplay == nil {
            let altSerial: UInt32 = (configuration.serialNumber &+ 1) == 0 ? 2 : (configuration.serialNumber &+ 1)
            candidateDisplay = Self.instantiateDisplay(
                displayClass: displayClass,
                descriptor: makeDescriptor(serialNumber: altSerial)
            )
        }

        guard let display = candidateDisplay else {
            throw VirtualDisplayError.creationFailed
        }

        guard Self.apply(settings: configuration.settings, to: display, settingsClass: settingsClass, modeClass: modeClass) else {
            throw VirtualDisplayError.applySettingsFailed
        }

        let displayID = (display.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard displayID != 0 else {
            throw VirtualDisplayError.creationFailed
        }

        guard Self.activateTargetDisplayMode(displayID: displayID, settings: configuration.settings) else {
            autoreleasepool { _ = display }
            throw VirtualDisplayError.applySettingsFailed
        }

        // Hold strong reference to `display` inside a box until `destroy()` releases it.
        let box = DisplayBox(display)
        return VirtualDisplayInstance(
            displayID: displayID,
            applySettings: { newSettings in
                guard let current = box.object else { return false }
                let applied = Self.apply(settings: newSettings, to: current, settingsClass: settingsClass, modeClass: modeClass)
                guard applied else { return false }
                guard Self.activateTargetDisplayMode(displayID: displayID, settings: newSettings) else {
                    return false
                }
                return true
            },
            destroy: {
                autoreleasepool {
                    box.object = nil
                }
            }
        )
    }

    private static func instantiateDisplay(displayClass: NSObject.Type, descriptor: NSObject) -> NSObject? {
        let allocSel = sel_registerName("alloc")
        let initSel = sel_registerName("initWithDescriptor:")
        guard let allocMethod = class_getClassMethod(displayClass, allocSel),
              let initMethod = class_getInstanceMethod(displayClass, initSel) else {
            return nil
        }

        typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitIMP = @convention(c) (UnsafeMutableRawPointer, Selector, NSObject) -> Unmanaged<NSObject>?

        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocIMP.self)
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitIMP.self)

        guard let allocated = allocFn(displayClass, allocSel) else { return nil }
        return initFn(allocated.toOpaque(), initSel, descriptor)?.takeRetainedValue()
    }

    private static func instantiateMode(modeClass: NSObject.Type, spec: VirtualDisplayModeSpec) -> NSObject? {
        let allocSel = sel_registerName("alloc")
        let initSel = sel_registerName("initWithWidth:height:refreshRate:")
        guard let allocMethod = class_getClassMethod(modeClass, allocSel),
              let initMethod = class_getInstanceMethod(modeClass, initSel) else {
            return nil
        }

        typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitModeIMP = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?

        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocIMP.self)
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitModeIMP.self)

        guard let allocated = allocFn(modeClass, allocSel) else { return nil }
        return initFn(
            allocated.toOpaque(),
            initSel,
            UInt32(clamping: spec.width),
            UInt32(clamping: spec.height),
            spec.refreshRate
        )?.takeRetainedValue()
    }

    private static func apply(
        settings: VirtualDisplaySettingsSpec,
        to display: NSObject,
        settingsClass: NSObject.Type,
        modeClass: NSObject.Type
    ) -> Bool {
        let refreshRate = settings.modes.first?.refreshRate ?? 60.0
        let unifiedModeSpecs: [VirtualDisplayModeSpec] = [
            VirtualDisplayModeSpec(width: 5120, height: 2880, refreshRate: refreshRate),
            VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: refreshRate),
            VirtualDisplayModeSpec(width: 2560, height: 1440, refreshRate: refreshRate),
            VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: refreshRate)
        ]

        let settingsObj = settingsClass.init()
        settingsObj.setValue(NSNumber(value: 1), forKey: "hiDPI")
        let requested = settings.modes.allSatisfy(unifiedModeSpecs.contains) ? unifiedModeSpecs : settings.modes
        let modes = requested.compactMap { instantiateMode(modeClass: modeClass, spec: $0) }
        settingsObj.setValue(modes, forKey: "modes")

        let applySel = sel_registerName("applySettings:")
        guard let applyMethod = class_getInstanceMethod(type(of: display), applySel) else {
            return false
        }
        typealias ApplyIMP = @convention(c) (NSObject, Selector, NSObject) -> Bool
        let applyFn = unsafeBitCast(method_getImplementation(applyMethod), to: ApplyIMP.self)
        return applyFn(display, applySel, settingsObj)
    }

    @discardableResult
    private static func activateTargetDisplayMode(
        displayID: CGDirectDisplayID,
        settings: VirtualDisplaySettingsSpec
    ) -> Bool {
        let targetLogicalW = Int(settings.targetLogicalWidth)
        let targetLogicalH = Int(settings.targetLogicalHeight)
        let targetBackingW = Int(settings.targetBackingWidth)
        let targetBackingH = Int(settings.targetBackingHeight)
        let targetRefresh = settings.modes.first?.refreshRate ?? 60.0
        let options: CFDictionary = [
            kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!
        ] as CFDictionary

        let matchesTarget: (CGDisplayMode) -> Bool = { mode in
            mode.width == targetLogicalW &&
            mode.height == targetLogicalH &&
            mode.pixelWidth == targetBackingW &&
            mode.pixelHeight == targetBackingH
        }

        let deadline = Date().addingTimeInterval(1.2)
        var lastApplyAt: Date? = nil
        while true {
            if let currentMode = CGDisplayCopyDisplayMode(displayID), matchesTarget(currentMode) {
                return true
            }

            let shouldAttemptApply = lastApplyAt.map { Date().timeIntervalSince($0) >= 0.15 } ?? true
            if shouldAttemptApply,
               let allModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] {
                let matches = allModes.filter(matchesTarget)
                if let targetMode = matches.sorted(by: { lhs, rhs in
                    let lhsRateDelta = abs(lhs.refreshRate - targetRefresh)
                    let rhsRateDelta = abs(rhs.refreshRate - targetRefresh)
                    if lhsRateDelta != rhsRateDelta {
                        return lhsRateDelta < rhsRateDelta
                    }
                    return lhs.isUsableForDesktopGUI() && !rhs.isUsableForDesktopGUI()
                }).first {
                    let applyMode = { () -> Bool in
                        var cfg: CGDisplayConfigRef?
                        guard CGBeginDisplayConfiguration(&cfg) == .success, let configRef = cfg else {
                            return false
                        }
                        if CGConfigureDisplayWithDisplayMode(configRef, displayID, targetMode, nil) == .success {
                            return CGCompleteDisplayConfiguration(configRef, .forAppOnly) == .success
                        } else {
                            CGCancelDisplayConfiguration(configRef)
                            return false
                        }
                    }

                    let configured: Bool
                    if Thread.isMainThread {
                        configured = applyMode()
                    } else {
                        configured = DispatchQueue.main.sync(execute: applyMode)
                    }
                    if configured {
                        lastApplyAt = Date()
                        if let currentMode = CGDisplayCopyDisplayMode(displayID), matchesTarget(currentMode) {
                            return true
                        }
                    }
                }
            }

            if Date() >= deadline {
                if let currentMode = CGDisplayCopyDisplayMode(displayID), matchesTarget(currentMode) {
                    return true
                }
                return false
            }

            if Thread.isMainThread {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.025))
            } else {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
    }
}

public protocol DisplayMirrorControlling: Sendable {
    func mirrorDisplay(physicalDisplayID: UInt32, ontoVirtualDisplayID virtualDisplayID: UInt32) async throws -> UInt32
    func unmirrorDisplay(physicalDisplayID: UInt32)
    func unmirrorDisplayIfPaired(physicalDisplayID: UInt32, expectedVirtualDisplayID: UInt32)
    func waitForUnmirroredRestoration(physicalDisplayID: UInt32) async
}

public extension DisplayMirrorControlling {
    func unmirrorDisplayIfPaired(physicalDisplayID: UInt32, expectedVirtualDisplayID: UInt32) {
        unmirrorDisplay(physicalDisplayID: physicalDisplayID)
    }
}

public final class CoreGraphicsDisplayMirrorController: DisplayMirrorControlling, @unchecked Sendable {
    public init() {}

    public func mirrorDisplay(
        physicalDisplayID: UInt32,
        ontoVirtualDisplayID virtualDisplayID: UInt32
    ) async throws -> UInt32 {
        let clock = ContinuousClock()
        let onlineDeadline = clock.now + .seconds(4)
        var isOnline = Self.onlineDisplayIDs().contains(virtualDisplayID)
        while !isOnline && clock.now < onlineDeadline {
            try await Task.sleep(for: .milliseconds(40))
            isOnline = Self.onlineDisplayIDs().contains(virtualDisplayID)
        }
        guard isOnline else {
            throw VirtualDisplayError.mirrorConfigurationFailed
        }

        let configured = await MainActor.run { () -> Bool in
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let configRef = config {
                if CGConfigureDisplayMirrorOfDisplay(configRef, physicalDisplayID, virtualDisplayID) == .success {
                    if CGCompleteDisplayConfiguration(configRef, .forAppOnly) == .success {
                        return true
                    }
                } else {
                    CGCancelDisplayConfiguration(configRef)
                }
            }

            var config2: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config2) == .success, let configRef2 = config2 {
                if CGConfigureDisplayMirrorOfDisplay(configRef2, virtualDisplayID, physicalDisplayID) == .success {
                    if CGCompleteDisplayConfiguration(configRef2, .forAppOnly) == .success {
                        return true
                    }
                } else {
                    CGCancelDisplayConfiguration(configRef2)
                }
            }

            return false
        }

        guard configured else {
            throw VirtualDisplayError.mirrorConfigurationFailed
        }

        let activeDeadline = clock.now + .milliseconds(2500)
        while clock.now < activeDeadline {
            let activeIDs = Self.activeDisplayIDs()
            let isPhysicalInMirrorSet = CGDisplayIsInMirrorSet(physicalDisplayID) != 0
            let physicalMirrorMaster = CGDisplayMirrorsDisplay(physicalDisplayID)
            let virtualMirrorMaster = CGDisplayMirrorsDisplay(virtualDisplayID)
            let probeDisplayID: CGDirectDisplayID
            if physicalMirrorMaster == virtualDisplayID && activeIDs.contains(virtualDisplayID) {
                probeDisplayID = virtualDisplayID
            } else if virtualMirrorMaster == physicalDisplayID && activeIDs.contains(physicalDisplayID) {
                probeDisplayID = physicalDisplayID
            } else if activeIDs.contains(virtualDisplayID) {
                probeDisplayID = virtualDisplayID
            } else {
                probeDisplayID = physicalDisplayID
            }
            let currentMode = CGDisplayCopyDisplayMode(probeDisplayID)
            let logicalSize = currentMode.map { ($0.width, $0.height) }
            let pixelSize = currentMode.map { ($0.pixelWidth, $0.pixelHeight) }
            if let verifiedID = Self.verifyMirrored16x9Topology(
                physicalDisplayID: physicalDisplayID,
                virtualDisplayID: virtualDisplayID,
                activeIDs: activeIDs,
                isPhysicalInMirrorSet: isPhysicalInMirrorSet,
                physicalMirrorMaster: physicalMirrorMaster,
                virtualMirrorMaster: virtualMirrorMaster,
                logicalSize: logicalSize,
                pixelSize: pixelSize
            ) {
                return verifiedID
            }
            try await Task.sleep(for: .milliseconds(40))
        }

        throw VirtualDisplayError.mirrorConfigurationFailed
    }

    public static func verifyMirrored16x9Topology(
        physicalDisplayID: UInt32,
        virtualDisplayID: UInt32,
        activeIDs: [UInt32],
        isPhysicalInMirrorSet: Bool,
        physicalMirrorMaster: UInt32,
        virtualMirrorMaster: UInt32,
        logicalSize: (Int, Int)?,
        pixelSize: (Int, Int)?
    ) -> UInt32? {
        guard isPhysicalInMirrorSet else { return nil }
        guard physicalMirrorMaster == virtualDisplayID || virtualMirrorMaster == physicalDisplayID else {
            return nil
        }

        let candidateDisplayID: UInt32
        if physicalMirrorMaster == virtualDisplayID, activeIDs.contains(virtualDisplayID) {
            candidateDisplayID = virtualDisplayID
        } else if virtualMirrorMaster == physicalDisplayID, activeIDs.contains(physicalDisplayID) {
            candidateDisplayID = physicalDisplayID
        } else if activeIDs.contains(virtualDisplayID) {
            candidateDisplayID = virtualDisplayID
        } else if activeIDs.contains(physicalDisplayID) {
            candidateDisplayID = physicalDisplayID
        } else {
            return nil
        }

        guard let (logicalW, logicalH) = logicalSize, logicalW > 0, logicalH > 0,
              let (pixelW, pixelH) = pixelSize, pixelW > 0, pixelH > 0 else {
            return nil
        }

        let expectedRatio = 16.0 / 9.0
        let logicalRatio = Double(logicalW) / Double(logicalH)
        let pixelRatio = Double(pixelW) / Double(pixelH)
        guard abs(logicalRatio - expectedRatio) <= 0.02,
              abs(pixelRatio - expectedRatio) <= 0.02 else {
            return nil
        }

        return candidateDisplayID
    }

    public func unmirrorDisplay(physicalDisplayID: UInt32) {
        let performUnmirror = {
            var targetsToUnmirror: [CGDirectDisplayID] = []
            if CGDisplayMirrorsDisplay(physicalDisplayID) != kCGNullDirectDisplay {
                targetsToUnmirror.append(physicalDisplayID)
            }
            for vid in Self.onlineDisplayIDs() {
                if PhysicalDisplayEnumerator.isQuickScreenVirtualDisplay(
                    vendorID: CGDisplayVendorNumber(vid),
                    productID: CGDisplayModelNumber(vid)
                ), CGDisplayMirrorsDisplay(vid) == physicalDisplayID {
                    if !targetsToUnmirror.contains(vid) {
                        targetsToUnmirror.append(vid)
                    }
                }
            }
            guard !targetsToUnmirror.isEmpty else { return }

            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let configRef = config else { return }
            var anyConfigured = false
            for targetID in targetsToUnmirror {
                if CGConfigureDisplayMirrorOfDisplay(configRef, targetID, kCGNullDirectDisplay) == .success {
                    anyConfigured = true
                }
            }
            if anyConfigured {
                _ = CGCompleteDisplayConfiguration(configRef, .forAppOnly)
            } else {
                CGCancelDisplayConfiguration(configRef)
            }
        }

        if Thread.isMainThread {
            performUnmirror()
        } else {
            DispatchQueue.main.sync(execute: performUnmirror)
        }
    }

    public func unmirrorDisplayIfPaired(physicalDisplayID: UInt32, expectedVirtualDisplayID: UInt32) {
        guard physicalDisplayID != kCGNullDirectDisplay,
              expectedVirtualDisplayID != kCGNullDirectDisplay else {
            return
        }
        let performUnmirror = {
            var targetsToUnmirror: [CGDirectDisplayID] = []
            if CGDisplayMirrorsDisplay(physicalDisplayID) == expectedVirtualDisplayID {
                targetsToUnmirror.append(physicalDisplayID)
            }
            if CGDisplayMirrorsDisplay(expectedVirtualDisplayID) == physicalDisplayID {
                targetsToUnmirror.append(expectedVirtualDisplayID)
            }
            guard !targetsToUnmirror.isEmpty else { return }

            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let configRef = config else { return }
            var anyConfigured = false
            for targetID in targetsToUnmirror {
                if CGConfigureDisplayMirrorOfDisplay(configRef, targetID, kCGNullDirectDisplay) == .success {
                    anyConfigured = true
                }
            }
            if anyConfigured {
                _ = CGCompleteDisplayConfiguration(configRef, .forAppOnly)
            } else {
                CGCancelDisplayConfiguration(configRef)
            }
        }

        if Thread.isMainThread {
            performUnmirror()
        } else {
            DispatchQueue.main.sync(execute: performUnmirror)
        }
    }

    public func waitForUnmirroredRestoration(physicalDisplayID: UInt32) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(1500)
        while clock.now < deadline {
            if CGDisplayIsInMirrorSet(physicalDisplayID) == 0,
               Self.activeDisplayIDs().contains(physicalDisplayID) {
                return
            }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

public final class VirtualDisplayManager: VirtualDisplayManaging, @unchecked Sendable {
    private final class MirrorSetupLease {
        let opID: UInt64
        let instance: VirtualDisplayInstance
        let physicalDisplayID: UInt32
        var instanceDestroyed: Bool = false
        var unmirrored: Bool = false

        init(opID: UInt64, instance: VirtualDisplayInstance, physicalDisplayID: UInt32) {
            self.opID = opID
            self.instance = instance
            self.physicalDisplayID = physicalDisplayID
        }
    }

    private struct DetachedTopologyState {
        let opID: UInt64
        let lease: MirrorSetupLease?
        let nonMirrorInstance: VirtualDisplayInstance?
        let mirroredPhysicalID: UInt32?
    }

    private let runtime: any VirtualDisplayRuntime
    private let mirrorController: any DisplayMirrorControlling
    private let lock = NSLock()
    private var nextOperationID: UInt64 = 0
    private var activeOperationID: UInt64 = 0
    private var activeMirrorLease: MirrorSetupLease?
    private var currentInstance: VirtualDisplayInstance?
    private var currentHandle: VirtualDisplayHandle?
    private var currentMirroredPhysicalID: UInt32?
    private var currentMirroredVirtualID: UInt32?

    public init(
        runtime: any VirtualDisplayRuntime = CoreGraphicsVirtualDisplayRuntime(),
        mirrorController: any DisplayMirrorControlling = CoreGraphicsDisplayMirrorController()
    ) {
        self.runtime = runtime
        self.mirrorController = mirrorController
    }

    public var activeDisplay: VirtualDisplayHandle? {
        lock.lock()
        defer { lock.unlock() }
        return currentHandle
    }

    public var isHardwareMirrorActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentMirroredPhysicalID != nil && currentHandle != nil
    }

    public var mirroredPhysicalDisplayID: UInt32? {
        lock.lock()
        defer { lock.unlock() }
        return currentMirroredPhysicalID
    }

    public func createDisplay(
        forDeviceID deviceID: String,
        name: String,
        preset: VirtualDisplayPreset
    ) throws -> VirtualDisplayHandle {
        let detached = advanceOperationAndDetachState()
        let myOpID = detached.opID
        tearDownDetachedStateSync(detached)

        let config = VirtualDisplayConfiguration.make(deviceID: deviceID, name: name, preset: preset)
        let instance = try runtime.createDisplay(configuration: config)
        let handle = VirtualDisplayHandle(
            displayID: instance.displayID,
            serialNumber: config.serialNumber,
            deviceID: deviceID,
            preset: preset
        )
        let committed = lock.withLock { () -> Bool in
            guard activeOperationID == myOpID else { return false }
            activeMirrorLease = nil
            currentInstance = instance
            currentHandle = handle
            currentMirroredPhysicalID = nil
            currentMirroredVirtualID = nil
            return true
        }
        guard committed else {
            instance.destroy()
            throw CancellationError()
        }
        return handle
    }

    public func startHardwareMirror16x9(
        physicalDisplayID: UInt32,
        forDeviceID deviceID: String,
        name: String
    ) async throws -> VirtualDisplayHandle {
        let detached = advanceOperationAndDetachState()
        let myOpID = detached.opID
        tearDownDetachedStateSync(detached)
        if let prevMirroredID = detached.mirroredPhysicalID {
            await mirrorController.waitForUnmirroredRestoration(physicalDisplayID: prevMirroredID)
        }

        guard lock.withLock({ activeOperationID == myOpID }) else {
            throw CancellationError()
        }

        let config = VirtualDisplayConfiguration.makeMirror16x9(deviceID: deviceID, name: name)
        let instance = try runtime.createDisplay(configuration: config)

        let lease: MirrorSetupLease? = lock.withLock {
            guard activeOperationID == myOpID else { return nil }
            let newLease = MirrorSetupLease(
                opID: myOpID,
                instance: instance,
                physicalDisplayID: physicalDisplayID
            )
            activeMirrorLease = newLease
            currentInstance = instance
            currentHandle = nil
            currentMirroredPhysicalID = physicalDisplayID
            currentMirroredVirtualID = instance.displayID
            return newLease
        }
        guard let lease else {
            instance.destroy()
            throw CancellationError()
        }

        do {
            let captureDisplayID = try await mirrorController.mirrorDisplay(
                physicalDisplayID: physicalDisplayID,
                ontoVirtualDisplayID: instance.displayID
            )
            let handle = VirtualDisplayHandle(
                displayID: captureDisplayID,
                serialNumber: config.serialNumber,
                deviceID: deviceID,
                preset: .hd1080p60
            )

            enum CommitResult {
                case committed(VirtualDisplayHandle)
                case stale(needUnmirror: Bool, needDestroy: Bool)
            }

            let commitResult = lock.withLock { () -> CommitResult in
                if activeOperationID == myOpID && activeMirrorLease === lease {
                    currentHandle = handle
                    return .committed(handle)
                }
                let needDestroy = !lease.instanceDestroyed
                lease.instanceDestroyed = true
                let isOwnedOrNoOtherMirrorOnPhysical =
                    currentMirroredPhysicalID != physicalDisplayID ||
                    currentMirroredVirtualID == lease.instance.displayID
                let needUnmirror = isOwnedOrNoOtherMirrorOnPhysical && !lease.unmirrored
                lease.unmirrored = true
                return .stale(needUnmirror: needUnmirror, needDestroy: needDestroy)
            }

            switch commitResult {
            case .committed(let committedHandle):
                return committedHandle
            case .stale(let needUnmirror, let needDestroy):
                if needUnmirror {
                    mirrorController.unmirrorDisplayIfPaired(
                        physicalDisplayID: physicalDisplayID,
                        expectedVirtualDisplayID: lease.instance.displayID
                    )
                }
                if needDestroy {
                    lease.instance.destroy()
                }
                throw CancellationError()
            }
        } catch {
            let (needUnmirror, needDestroy) = lock.withLock { () -> (Bool, Bool) in
                if activeOperationID == myOpID && activeMirrorLease === lease {
                    activeMirrorLease = nil
                    currentInstance = nil
                    currentHandle = nil
                    currentMirroredPhysicalID = nil
                    currentMirroredVirtualID = nil
                }
                let isOwnedOrNoOtherMirrorOnPhysical =
                    currentMirroredPhysicalID != physicalDisplayID ||
                    currentMirroredVirtualID == lease.instance.displayID
                let needUnmirror = isOwnedOrNoOtherMirrorOnPhysical && !lease.unmirrored
                lease.unmirrored = true
                let needDestroy = !lease.instanceDestroyed
                lease.instanceDestroyed = true
                return (needUnmirror, needDestroy)
            }
            if needUnmirror {
                mirrorController.unmirrorDisplayIfPaired(
                    physicalDisplayID: physicalDisplayID,
                    expectedVirtualDisplayID: lease.instance.displayID
                )
            }
            if needDestroy {
                lease.instance.destroy()
            }
            throw error
        }
    }

    public func updatePreset(_ preset: VirtualDisplayPreset) throws {
        let (instance, handle, opID) = try lock.withLock { () -> (VirtualDisplayInstance, VirtualDisplayHandle, UInt64) in
            guard let instance = currentInstance, let handle = currentHandle else {
                throw VirtualDisplayError.noActiveDisplay
            }
            return (instance, handle, activeOperationID)
        }

        let settings = VirtualDisplayConfiguration.settings(for: preset)
        guard instance.applySettings(settings) else {
            throw VirtualDisplayError.applySettingsFailed
        }

        let updated = VirtualDisplayHandle(
            displayID: handle.displayID,
            serialNumber: handle.serialNumber,
            deviceID: handle.deviceID,
            preset: preset
        )
        lock.withLock {
            if activeOperationID == opID {
                currentHandle = updated
            }
        }
    }

    public func destroyDisplay() {
        let detached = advanceOperationAndDetachState()
        tearDownDetachedStateSync(detached)
    }

    public func stopAndDestroyDisplayAsync() async {
        let detached = advanceOperationAndDetachState()
        tearDownDetachedStateSync(detached)
        if let mirroredID = detached.mirroredPhysicalID {
            await mirrorController.waitForUnmirroredRestoration(physicalDisplayID: mirroredID)
        }
    }

    private func advanceOperationAndDetachState() -> DetachedTopologyState {
        lock.withLock {
            nextOperationID &+= 1
            let opID = nextOperationID
            activeOperationID = opID
            let lease = activeMirrorLease
            let instance = currentInstance
            let mirroredID = currentMirroredPhysicalID
            activeMirrorLease = nil
            currentInstance = nil
            currentHandle = nil
            currentMirroredPhysicalID = nil
            currentMirroredVirtualID = nil
            return DetachedTopologyState(
                opID: opID,
                lease: lease,
                nonMirrorInstance: lease == nil ? instance : nil,
                mirroredPhysicalID: lease?.physicalDisplayID ?? mirroredID
            )
        }
    }

    private func tearDownDetachedStateSync(_ detached: DetachedTopologyState) {
        if let lease = detached.lease {
            let (needUnmirror, needDestroy) = lock.withLock { () -> (Bool, Bool) in
                let needUnmirror = !lease.unmirrored
                lease.unmirrored = true
                let needDestroy = !lease.instanceDestroyed
                lease.instanceDestroyed = true
                return (needUnmirror, needDestroy)
            }
            if needUnmirror {
                mirrorController.unmirrorDisplayIfPaired(
                    physicalDisplayID: lease.physicalDisplayID,
                    expectedVirtualDisplayID: lease.instance.displayID
                )
            }
            if needDestroy {
                lease.instance.destroy()
            }
        } else {
            if let mirroredID = detached.mirroredPhysicalID {
                mirrorController.unmirrorDisplay(physicalDisplayID: mirroredID)
            }
            detached.nonMirrorInstance?.destroy()
        }
    }

    deinit {
        destroyDisplay()
    }
}
