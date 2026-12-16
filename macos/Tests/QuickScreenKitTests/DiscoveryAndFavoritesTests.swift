import XCTest
@testable import QuickScreenKit

final class DiscoveryAndFavoritesTests: XCTestCase {
    func testParsesQuickScreenTxtRecordIntoDiscoveredDevice() throws {
        let txt: [String: String] = [
            "v": "1",
            "id": "qs-8f4a21c9",
            "room": "302 观澜会议室",
            "org": "Wujie Studio",
            "codecs": "h265,h264",
            "max_res": "3840x2160@60",
            "pin": "1",
            "busy": "0",
            "preempt": "last",
            "ver": "1.0.0"
        ]

        let device = try DiscoveredDevice.fromBonjour(
            instanceName: "302 观澜会议室",
            host: "192.168.1.88",
            port: 9870,
            txtRecord: txt
        )

        XCTAssertEqual(device.id, "qs-8f4a21c9")
        XCTAssertEqual(device.roomName, "302 观澜会议室")
        XCTAssertEqual(device.organizationName, "Wujie Studio")
        XCTAssertEqual(device.host, "192.168.1.88")
        XCTAssertEqual(device.port, 9870)
        XCTAssertEqual(device.supportedCodecs, [.h265, .h264])
        XCTAssertEqual(device.maxResolution, "3840x2160@60")
        XCTAssertTrue(device.requiresPin)
        XCTAssertFalse(device.isBusy)
        XCTAssertEqual(device.preemptionPolicy, .lastWins)
        XCTAssertEqual(device.appVersion, "1.0.0")
        XCTAssertEqual(device.quickConnectCode, "000-5CC")
    }

    func testParsesFirstLockedPreemptionAndBusyFlags() throws {
        let txt: [String: String] = [
            "v": "1",
            "id": "qs-11223344",
            "room": "Boardroom A",
            "org": "",
            "codecs": "h264",
            "max_res": "1920x1080@60",
            "pin": "0",
            "busy": "1",
            "preempt": "lock",
            "ver": "1.0.1"
        ]

        let device = try DiscoveredDevice.fromBonjour(
            instanceName: "Boardroom A",
            host: "10.0.0.12",
            port: 9870,
            txtRecord: txt
        )
        XCTAssertFalse(device.requiresPin)
        XCTAssertTrue(device.isBusy)
        XCTAssertEqual(device.preemptionPolicy, .firstLocked)
        XCTAssertEqual(device.supportedCodecs, [.h264])
    }

    func testFavoritesStorePersistsAndReloadsStarredIds() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-fav-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("favorites.json")
        let store1 = FavoritesStore(storageURL: fileURL)
        XCTAssertTrue(store1.starredDeviceIDs.isEmpty)

        store1.toggleFavorite(deviceID: "qs-8f4a21c9")
        XCTAssertTrue(store1.isFavorite(deviceID: "qs-8f4a21c9"))

        // Reload from disk in a fresh store instance
        let store2 = FavoritesStore(storageURL: fileURL)
        XCTAssertTrue(store2.isFavorite(deviceID: "qs-8f4a21c9"))

        store2.toggleFavorite(deviceID: "qs-8f4a21c9")
        XCTAssertFalse(store2.isFavorite(deviceID: "qs-8f4a21c9"))

        let store3 = FavoritesStore(storageURL: fileURL)
        XCTAssertFalse(store3.isFavorite(deviceID: "qs-8f4a21c9"))
    }

    @MainActor
    func testDiscoveryRegistryMergesUpdatesAndSortsStarredFirst() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-disc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favorites = FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        let registry = DeviceDiscoveryRegistry(favorites: favorites)

        let livingRoom = DiscoveredDevice(
            id: "qs-living",
            roomName: "Zebra Living Room",
            organizationName: "Home",
            host: "192.168.1.50",
            port: 9870
        )
        let alphaRoom = DiscoveredDevice(
            id: "qs-alpha",
            roomName: "Alpha Conference",
            organizationName: "Office",
            host: "192.168.1.51",
            port: 9870
        )

        registry.upsert(livingRoom)
        registry.upsert(alphaRoom)
        XCTAssertEqual(registry.devices.map(\.id), ["qs-alpha", "qs-living"])

        registry.toggleFavorite(deviceID: "qs-living")
        XCTAssertEqual(registry.devices.map(\.id), ["qs-living", "qs-alpha"])

        // Upsert with updated busy status replaces in-place
        var updatedAlpha = alphaRoom
        updatedAlpha.isBusy = true
        registry.upsert(updatedAlpha)
        XCTAssertEqual(registry.devices.count, 2)
        XCTAssertTrue(registry.devices.first(where: { $0.id == "qs-alpha" })?.isBusy == true)

        registry.remove(deviceID: "qs-alpha")
        XCTAssertEqual(registry.devices.map(\.id), ["qs-living"])
    }

    @MainActor
    func testBonjourRemovalUsesStableServiceIdentityInsteadOfRoomName() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-svc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favorites = FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        let registry = DeviceDiscoveryRegistry(favorites: favorites)

        let tvA = DiscoveredDevice(id: "qs-tv-a", roomName: "海棠厅", host: "192.168.1.10", port: 9870)
        let tvB = DiscoveredDevice(id: "qs-tv-b", roomName: "海棠厅", host: "192.168.1.11", port: 9870)

        registry.upsertBonjourDevice(tvA, serviceKey: "svc-a._quickscreen._tcp.local.")
        registry.upsertBonjourDevice(tvB, serviceKey: "svc-b._quickscreen._tcp.local.")
        XCTAssertEqual(registry.devices.count, 2)

        // Removing svc-a must remove ONLY qs-tv-a even though qs-tv-b shares the exact same roomName!
        registry.removeBonjourService(serviceKey: "svc-a._quickscreen._tcp.local.")
        XCTAssertEqual(registry.devices.map(\.id), ["qs-tv-b"])
    }

    @MainActor
    func testOfflineFavoritesPersistLastAddressAndExposeRetryList() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-offline-fav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let favorites = FavoritesStore(storageURL: favURL)
        let registry = DeviceDiscoveryRegistry(favorites: favorites)

        let tv = DiscoveredDevice(
            id: "qs-fav-1",
            roomName: "紫荆会议室",
            organizationName: "HQ",
            host: "192.168.1.88",
            port: 9870
        )
        registry.upsert(tv)
        registry.toggleFavorite(deviceID: tv.id)
        XCTAssertTrue(registry.offlineFavorites.isEmpty)

        // Device goes offline -> disappears from live list, appears in offlineFavorites with last known endpoint
        registry.remove(deviceID: tv.id)
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.count, 1)
        XCTAssertEqual(registry.offlineFavorites.first?.id, "qs-fav-1")
        XCTAssertEqual(registry.offlineFavorites.first?.host, "192.168.1.88")
        XCTAssertEqual(registry.offlineFavorites.first?.port, 9870)
        XCTAssertEqual(registry.offlineFavorites.first?.roomName, "紫荆会议室")

        // Reload in a brand-new store & registry -> offline favorite is still persisted!
        let reloadedRegistry = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: favURL))
        XCTAssertEqual(reloadedRegistry.offlineFavorites.count, 1)
        XCTAssertEqual(reloadedRegistry.offlineFavorites.first?.host, "192.168.1.88")
    }

    @MainActor
    func testTargetTVSelectionNeverSilentlyFallsBackWhenChosenTVGoesOffline() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-target-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registry = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json")))
        let tvA = DiscoveredDevice(id: "qs-a", roomName: "海棠厅", host: "192.168.1.10", port: 9870)
        let tvB = DiscoveredDevice(id: "qs-b", roomName: "银杏厅", host: "192.168.1.11", port: 9870)
        registry.upsert(tvA)
        registry.upsert(tvB)

        let selectedID = "qs-a"
        XCTAssertEqual(registry.resolveLockedDevice(id: selectedID)?.id, "qs-a")

        // Chosen TV goes offline while tvB remains online -> MUST return nil, NEVER fall back to tvB!
        registry.remove(deviceID: "qs-a")
        XCTAssertNil(registry.resolveLockedDevice(id: selectedID))
        XCTAssertEqual(registry.devices.map(\.id), ["qs-b"])
    }

    func testTrustedDeviceCertStoreImplementsTOFUAndDetectsFingerprintMismatch() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-tofu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("trusted_certs.json")
        let store1 = TrustedDeviceCertStore(storageURL: storeURL)

        XCTAssertNil(store1.expectedFingerprint(forDeviceID: "qs-tv-1"))
        let first = store1.verifyOrTrust(deviceID: "qs-tv-1", fingerprint: "AABBCCDD1122")
        XCTAssertEqual(first, .firstTrust)

        // Reload from disk -> fingerprint persists
        let store2 = TrustedDeviceCertStore(storageURL: storeURL)
        XCTAssertEqual(store2.expectedFingerprint(forDeviceID: "qs-tv-1"), "aabbccdd1122")
        XCTAssertEqual(store2.verifyOrTrust(deviceID: "qs-tv-1", fingerprint: "aabbccdd1122"), .trusted)

        // Different cert fingerprint -> explicit mismatch rejection!
        XCTAssertEqual(
            store2.verifyOrTrust(deviceID: "qs-tv-1", fingerprint: "998877665544"),
            .mismatch(expected: "aabbccdd1122", actual: "998877665544")
        )
    }

    func testTrustedDeviceCertStoreUnifiesBonjourQuickConnectAndRawIPAndDetectsChanges() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-tofu-r5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("trusted_certs.json")
        let store = TrustedDeviceCertStore(storageURL: storeURL)
        let fp1 = String(repeating: "a1b2", count: 16)
        let fp2 = String(repeating: "c3d4", count: 16)

        // 1. Trust via Bonjour discovery (canonical deviceID + host)
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "tv-abc", host: "192.168.1.88", fingerprint: fp1),
            .firstTrust
        )

        // 2. Reconnect to SAME TV via Quick-Connect manual ID -> shares canonical record (.trusted, NOT .firstTrust)
        XCTAssertEqual(
            store.expectedFingerprint(forDeviceID: "manual-192.168.1.88-9870", host: "192.168.1.88"),
            fp1
        )
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "manual-192.168.1.88-9870", host: "192.168.1.88", fingerprint: fp1),
            .trusted
        )

        // 3. Reconnect via raw IP string -> shares canonical record (.trusted)
        XCTAssertEqual(
            store.expectedFingerprint(forDeviceID: "192.168.1.88"),
            fp1
        )
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "192.168.1.88", fingerprint: fp1),
            .trusted
        )

        // 4. Changed certificate at SAME host (via Quick-Connect or another deviceID at that IP) -> .mismatch!
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "manual-192.168.1.88-9870", host: "192.168.1.88", fingerprint: fp2),
            .mismatch(expected: fp1, actual: fp2)
        )
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "tv-different", host: "192.168.1.88", fingerprint: fp2),
            .mismatch(expected: fp1, actual: fp2)
        )

        // 5. Changed certificate at SAME deviceID even on a new DHCP IP -> .mismatch!
        XCTAssertEqual(
            store.verifyOrTrust(deviceID: "tv-abc", host: "192.168.1.99", fingerprint: fp2),
            .mismatch(expected: fp1, actual: fp2)
        )

        // 6. Explicit re-trust via Quick-Connect updates the unified record across reload!
        store.trust(fingerprint: fp2, forDeviceID: "manual-192.168.1.88-9870", host: "192.168.1.88")
        let reloaded = TrustedDeviceCertStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.expectedFingerprint(forDeviceID: "tv-abc", host: "192.168.1.88"), fp2)
        XCTAssertEqual(reloaded.expectedFingerprint(forDeviceID: "manual-192.168.1.88-9870", host: "192.168.1.88"), fp2)
        XCTAssertEqual(reloaded.verifyOrTrust(deviceID: "tv-abc", host: "192.168.1.88", fingerprint: fp2), .trusted)

        // 7. Readable 4-char block formatting for TV comparison
        let formatted = TrustedDeviceCertStore.formatFingerprint(fp1)
        XCTAssertTrue(formatted.contains("A1B2 A1B2"))
        XCTAssertTrue(formatted.contains("\n"))
    }

    @MainActor
    func testUpsertManualDeviceAddsResolvesAndSurvivesBonjourRemoval() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-manual-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registry = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json")))
        let endpoint = try QuickConnectResolver.resolve("127.0.0.1:9870")
        let manual = DiscoveredDevice.manual(from: endpoint)

        registry.upsertManualDevice(manual)
        XCTAssertEqual(registry.devices.count, 1)
        XCTAssertEqual(registry.resolveLockedDevice(id: manual.id), manual)

        // Repeated upsert updates in-place without duplicating
        registry.upsertManualDevice(manual)
        XCTAssertEqual(registry.devices.count, 1)

        // Bonjour device added & removed must not remove the manual device
        let bonjourTV = DiscoveredDevice(id: "qs-bj-1", roomName: "Bonjour TV", host: "192.168.1.20", port: 9870)
        registry.upsertBonjourDevice(bonjourTV, serviceKey: "bj._quickscreen._tcp.local.@en0")
        XCTAssertEqual(registry.devices.count, 2)
        registry.removeBonjourService(serviceKey: "bj._quickscreen._tcp.local.@en0")
        XCTAssertEqual(registry.devices.map(\.id), [manual.id])
    }
}
