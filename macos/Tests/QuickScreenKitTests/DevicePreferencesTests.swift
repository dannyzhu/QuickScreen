import XCTest
@testable import QuickScreenKit

@MainActor
final class DevicePreferencesTests: XCTestCase {
    private func storage() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("devices.json")
    }

    private func makeDevice(_ id: String, host: String = "192.168.8.56") -> DiscoveredDevice {
        DiscoveredDevice(id: id, roomName: "Common room", host: host)
    }

    func testSeparateProfilesRequireMatchingStableIdentityAndCertificateAfterRestart() async throws {
        let url = storage()
        let store = DevicePreferences(url: url)
        let device = makeDevice("stable-a")
        let a = try XCTUnwrap(DevicePreferenceIdentity(device, verifiedFingerprint: "AB"))
        let b = try XCTUnwrap(DevicePreferenceIdentity(makeDevice("stable-b"), verifiedFingerprint: "CD"))
        var first = CastPreferences()
        first.extended = .uhd4K2KHiDPI
        first.automatic = false
        first.fixedFPS = 24
        first.aspect = .fit16x9
        first.window = .uhd4K
        var second = CastPreferences()
        second.mode = .mirror
        second.audio = true
        second.dualAudio = true
        second.quality = .smooth
        second.automatic = true
        let all = Set(CastPreferences.Field.allCases)
        try store.save(first, fields: all, for: a)
        try store.save(second, fields: all, for: b)
        let fresh = DevicePreferences(url: url)
        var moved = makeDevice(device.id, host: "192.168.1.5")
        moved.roomName = "Renamed"
        let afterMove = try XCTUnwrap(DevicePreferenceIdentity(moved, verifiedFingerprint: "ab"))
        XCTAssertEqual(fresh.record(for: afterMove)?.resolved(over: second), first)
        XCTAssertEqual(fresh.record(for: b)?.resolved(over: first), second)
        for other in [makeDevice("stable-a"), makeDevice("stable-c")] {
            let changed = try XCTUnwrap(DevicePreferenceIdentity(other, verifiedFingerprint: "ZZ"))
            XCTAssertNil(fresh.record(for: changed))
        }
        let json = try String(contentsOf: url, encoding: .utf8)
        for secret in [device.host, device.roomName, "selectedWindowID", "windowTitle", "pin", "server"] {
            XCTAssertFalse(json.contains(secret))
        }
        XCTAssertNil(DevicePreferenceIdentity(device, verifiedFingerprint: nil))
        for id in ["", "manual-192.168.8.56-9870", "bonjour-192.168.8.56:9870", device.host] {
            XCTAssertNil(DevicePreferenceIdentity(makeDevice(id), verifiedFingerprint: "AB"))
        }
    }

    func testPartialOverridesFollowGlobalAndFalseSurvives() async throws {
        let url = storage()
        let store = DevicePreferences(url: url)
        let key = try XCTUnwrap(DevicePreferenceIdentity(makeDevice("a"), verifiedFingerprint: "aa"))
        try store.save(CastPreferences(), fields: [.automatic, .audio], for: key)
        var defaults = CastPreferences()
        defaults.mode = .appWindow
        defaults.audio = true
        defaults.automatic = true
        defaults.extended = .uhd4K60
        try store.saveDefaults(defaults)
        let loaded = DevicePreferences(url: url)
        let base = try XCTUnwrap(loaded.defaults)
        let effective = try XCTUnwrap(loaded.record(for: key)?.resolved(over: base))
        XCTAssertEqual(effective.mode, .appWindow)
        XCTAssertEqual(effective.extended, .uhd4K60)
        XCTAssertFalse(effective.automatic)
        XCTAssertFalse(effective.audio)
        let temporary = effective.overriding([.audio], with: defaults)
        XCTAssertTrue(temporary.audio)
        XCTAssertFalse(temporary.automatic)
        XCTAssertEqual(loaded.record(for: key)?.resolved(over: base), effective)
    }

    func testDowngradeAndAdviceCannotMutateSavedSelection() async throws {
        let url = storage()
        let store = DevicePreferences(url: url)
        var device = makeDevice("a")
        let key = try XCTUnwrap(DevicePreferenceIdentity(device, verifiedFingerprint: "aa"))
        var profile = CastPreferences()
        profile.extended = .uhd4KHiDPI
        profile.mirror = .uhd4K
        try store.save(profile, fields: [.extended, .mirror], for: key)
        let temporary = profile.suggested(height: 1080, fps: 20, for: device)
        XCTAssertEqual(temporary.extended, .hd1080p60)
        XCTAssertEqual(temporary.fixedFPS, 20)
        XCTAssertEqual(temporary.mirror, .uhd4K)
        device.maxResolution = "1920x1080@60"
        XCTAssertEqual(profile.clamped(to: device).extended, .hd1080p60)
        XCTAssertEqual(profile.clamped(to: device).mirror, .hd1080p)
        XCTAssertEqual(DevicePreferences(url: url).record(for: key)?.values, profile)
    }

    func testDisableReenableDeleteAndRecoverOtherDeviceFromCorruptFile() async throws {
        let url = storage()
        let store = DevicePreferences(url: url)
        let a = try XCTUnwrap(DevicePreferenceIdentity(makeDevice("a"), verifiedFingerprint: "aa"))
        let b = try XCTUnwrap(DevicePreferenceIdentity(makeDevice("b"), verifiedFingerprint: "bb"))
        var prefs = CastPreferences()
        prefs.mode = .appWindow
        for key in [a, b] { try store.save(prefs, fields: [.mode], for: key) }
        try store.setEnabled(false, for: a)
        XCTAssertEqual(store.record(for: a)?.resolved(over: CastPreferences()).mode, .extend)
        try store.setEnabled(true, for: a)
        XCTAssertEqual(store.record(for: a)?.resolved(over: CastPreferences()).mode, .appWindow)
        try store.clear(a)
        try Data("corrupt".utf8).write(to: url)
        let recovered = DevicePreferences(url: url)
        XCTAssertTrue(recovered.recovered)
        XCTAssertNil(recovered.record(for: a))
        XCTAssertEqual(recovered.record(for: b)?.values, prefs)
    }

    func testWriteFailurePreservesLastValidRecord() async throws {
        let url = storage()
        let store = DevicePreferences(url: url)
        let key = try XCTUnwrap(DevicePreferenceIdentity(makeDevice("a"), verifiedFingerprint: "aa"))
        try store.save(CastPreferences(), fields: [.mode], for: key)
        let record = store.record(for: key)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.clear(key))
        XCTAssertEqual(store.record(for: key), record)
    }
}
