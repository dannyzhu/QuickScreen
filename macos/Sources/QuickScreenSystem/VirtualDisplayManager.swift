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

    public init(hiDPI: Bool, modes: [VirtualDisplayModeSpec]) {
        self.hiDPI = hiDPI
        self.modes = modes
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

    public init(
        name: String,
        deviceID: String,
        vendorID: UInt32 = defaultVendorID,
        productID: UInt32 = defaultProductID,
        serialNumber: UInt32,
        maxPixelsWide: UInt,
        maxPixelsHigh: UInt,
        sizeInMillimeters: CGSize = CGSize(width: 1218, height: 685),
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
        case .hd1080p60:
            return VirtualDisplaySettingsSpec(
                hiDPI: false,
                modes: [VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: rate)]
            )
        case .uhd4K60:
            return VirtualDisplaySettingsSpec(
                hiDPI: false,
                modes: [VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: rate)]
            )
        case .uhd4KHiDPI:
            return VirtualDisplaySettingsSpec(
                hiDPI: true,
                modes: [
                    VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: rate),
                    VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: rate)
                ]
            )
        }
    }

    public static func make(deviceID: String, name: String, preset: VirtualDisplayPreset) -> VirtualDisplayConfiguration {
        let maxW = UInt(preset.pixelWidth)
        let maxH = UInt(preset.pixelHeight)
        return VirtualDisplayConfiguration(
            name: "QuickScreen · \(name)",
            deviceID: deviceID,
            serialNumber: serialNumber(forDeviceID: deviceID),
            maxPixelsWide: maxW,
            maxPixelsHigh: maxH,
            settings: settings(for: preset)
        )
    }
}

public enum VirtualDisplayError: Error, Sendable, Equatable, LocalizedError {
    case runtimeClassesUnavailable
    case creationFailed
    case applySettingsFailed
    case noActiveDisplay

    public var errorDescription: String? {
        switch self {
        case .runtimeClassesUnavailable:
            return "CGVirtualDisplay runtime classes are unavailable on this macOS version."
        case .creationFailed:
            return "Failed to instantiate CoreGraphics virtual display."
        case .applySettingsFailed:
            return "Failed to apply resolution/HiDPI settings to virtual display."
        case .noActiveDisplay:
            return "No active virtual display to update."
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
                NSNumber(value: max(UInt32(3840), UInt32(clamping: configuration.maxPixelsWide))),
                forKey: "maxPixelsWide"
            )
            descriptor.setValue(
                NSNumber(value: max(UInt32(2160), UInt32(clamping: configuration.maxPixelsHigh))),
                forKey: "maxPixelsHigh"
            )
            descriptor.setValue(NSValue(size: configuration.sizeInMillimeters), forKey: "sizeInMillimeters")
            descriptor.setValue(NSNumber(value: configuration.vendorID), forKey: "vendorID")
            descriptor.setValue(NSNumber(value: configuration.productID), forKey: "productID")
            descriptor.setValue(NSNumber(value: serialNumber), forKey: "serialNum")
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

        // Hold strong reference to `display` inside a box until `destroy()` releases it.
        let box = DisplayBox(display)
        return VirtualDisplayInstance(
            displayID: displayID,
            applySettings: { newSettings in
                guard let current = box.object else { return false }
                return Self.apply(settings: newSettings, to: current, settingsClass: settingsClass, modeClass: modeClass)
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
        let settingsObj = settingsClass.init()
        settingsObj.setValue(NSNumber(value: settings.hiDPI ? 1 : 0), forKey: "hiDPI")
        let modes = settings.modes.compactMap { instantiateMode(modeClass: modeClass, spec: $0) }
        settingsObj.setValue(modes, forKey: "modes")

        let applySel = sel_registerName("applySettings:")
        guard let applyMethod = class_getInstanceMethod(type(of: display), applySel) else {
            return false
        }
        typealias ApplyIMP = @convention(c) (NSObject, Selector, NSObject) -> Bool
        let applyFn = unsafeBitCast(method_getImplementation(applyMethod), to: ApplyIMP.self)
        return applyFn(display, applySel, settingsObj)
    }
}

public final class VirtualDisplayManager: VirtualDisplayManaging, @unchecked Sendable {
    private let runtime: any VirtualDisplayRuntime
    private let lock = NSLock()
    private var currentInstance: VirtualDisplayInstance?
    private var currentHandle: VirtualDisplayHandle?

    public init(runtime: any VirtualDisplayRuntime = CoreGraphicsVirtualDisplayRuntime()) {
        self.runtime = runtime
    }

    public var activeDisplay: VirtualDisplayHandle? {
        lock.lock()
        defer { lock.unlock() }
        return currentHandle
    }

    public func createDisplay(
        forDeviceID deviceID: String,
        name: String,
        preset: VirtualDisplayPreset
    ) throws -> VirtualDisplayHandle {
        destroyDisplay()
        let config = VirtualDisplayConfiguration.make(deviceID: deviceID, name: name, preset: preset)
        let instance = try runtime.createDisplay(configuration: config)
        let handle = VirtualDisplayHandle(
            displayID: instance.displayID,
            serialNumber: config.serialNumber,
            deviceID: deviceID,
            preset: preset
        )
        lock.lock()
        currentInstance = instance
        currentHandle = handle
        lock.unlock()
        return handle
    }

    public func updatePreset(_ preset: VirtualDisplayPreset) throws {
        lock.lock()
        guard let instance = currentInstance, let handle = currentHandle else {
            lock.unlock()
            throw VirtualDisplayError.noActiveDisplay
        }
        lock.unlock()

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
        lock.lock()
        currentHandle = updated
        lock.unlock()
    }

    public func destroyDisplay() {
        lock.lock()
        let instance = currentInstance
        currentInstance = nil
        currentHandle = nil
        lock.unlock()
        instance?.destroy()
    }

    deinit {
        destroyDisplay()
    }
}
