import XCTest
@testable import QuickScreenSystem
@testable import QuickScreenKit

private final class FakeVirtualDisplayRuntime: VirtualDisplayRuntime, @unchecked Sendable {
    var createdConfigs: [VirtualDisplayConfiguration] = []
    var appliedSettings: [VirtualDisplaySettingsSpec] = []
    var destroyedTokens: [UInt32] = []

    func createDisplay(configuration: VirtualDisplayConfiguration) throws -> VirtualDisplayInstance {
        createdConfigs.append(configuration)
        let id: UInt32 = 4242
        return VirtualDisplayInstance(
            displayID: id,
            applySettings: { [weak self] settings in
                self?.appliedSettings.append(settings)
                return true
            },
            destroy: { [weak self] in
                self?.destroyedTokens.append(id)
            }
        )
    }
}

final class VirtualDisplayManagerTests: XCTestCase {
    func testDeterministicSerialNumberHashFromDeviceID() {
        let s1 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9")
        let s2 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9")
        let s3 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-9999aaaa")

        XCTAssertNotEqual(s1, 0)
        XCTAssertEqual(s1, s2)
        XCTAssertNotEqual(s1, s3)
    }

    func testConfigurationPresetsFor1080p4KAnd4KHiDPI() {
        let hd = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .hd1080p60)
        XCTAssertFalse(hd.settings.hiDPI)
        XCTAssertEqual(hd.maxPixelsWide, 1920)
        XCTAssertEqual(hd.maxPixelsHigh, 1080)
        XCTAssertEqual(hd.settings.modes, [VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)])

        let uhd = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .uhd4K60)
        XCTAssertFalse(uhd.settings.hiDPI)
        XCTAssertEqual(uhd.maxPixelsWide, 3840)
        XCTAssertEqual(uhd.maxPixelsHigh, 2160)
        XCTAssertEqual(uhd.settings.modes, [VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60)])

        let hiDPI = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .uhd4KHiDPI)
        XCTAssertTrue(hiDPI.settings.hiDPI)
        XCTAssertEqual(hiDPI.maxPixelsWide, 3840)
        XCTAssertEqual(hiDPI.maxPixelsHigh, 2160)
        XCTAssertEqual(hiDPI.settings.modes, [
            VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60),
            VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)
        ])
    }

    func testVirtualDisplayManagerLifecycleCreateUpdateAndDestroy() throws {
        let runtime = FakeVirtualDisplayRuntime()
        let manager = VirtualDisplayManager(runtime: runtime)

        let handle = try manager.createDisplay(forDeviceID: "qs-8f4a21c9", name: "302 观澜会议室", preset: .uhd4KHiDPI)
        XCTAssertEqual(handle.displayID, 4242)
        XCTAssertEqual(handle.serialNumber, VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9"))
        XCTAssertEqual(manager.activeDisplay, handle)
        XCTAssertEqual(runtime.createdConfigs.count, 1)
        XCTAssertTrue(runtime.createdConfigs[0].settings.hiDPI)

        try manager.updatePreset(.hd1080p60)
        XCTAssertEqual(manager.activeDisplay?.preset, .hd1080p60)
        XCTAssertEqual(runtime.appliedSettings.count, 1)
        XCTAssertFalse(runtime.appliedSettings[0].hiDPI)

        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)
        XCTAssertEqual(runtime.destroyedTokens, [4242])
    }

    func testCoreGraphicsPrivateVirtualDisplayClassesExistOnMacOS() {
        XCTAssertTrue(CoreGraphicsVirtualDisplayRuntime.isSupportedOnCurrentHost())
    }

    func testCoreGraphicsRuntimeRepeatedCreateUpdateAndDestroySameDeviceWithoutLeak() throws {
        let manager = VirtualDisplayManager()

        // Cycle 1
        let h1 = try manager.createDisplay(forDeviceID: "manual-127.0.0.1-9870", name: "127.0.0.1", preset: .hd1080p60)
        XCTAssertNotEqual(h1.displayID, 0)

        // Live preset upgrade & downgrade
        try manager.updatePreset(.uhd4KHiDPI)
        XCTAssertEqual(manager.activeDisplay?.preset, .uhd4KHiDPI)
        try manager.updatePreset(.hd1080p60)
        XCTAssertEqual(manager.activeDisplay?.preset, .hd1080p60)

        // Destroy
        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)

        // Cycle 2 (exact same forDeviceID in same process)
        let h2 = try manager.createDisplay(forDeviceID: "manual-127.0.0.1-9870", name: "127.0.0.1", preset: .hd1080p60)
        XCTAssertNotEqual(h2.displayID, 0)
        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)
    }

    func testPhysicalDisplayFilterExcludesQuickScreenVirtualDisplayIDs() {
        XCTAssertTrue(PhysicalDisplayEnumerator.isQuickScreenVirtualDisplay(vendorID: 0x5153, productID: 0x1001))
        XCTAssertFalse(PhysicalDisplayEnumerator.isQuickScreenVirtualDisplay(vendorID: 0x0610, productID: 0xa05d))
    }
}
