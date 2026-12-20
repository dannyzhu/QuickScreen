import Observation
import XCTest
@testable import QuickScreenKit

final class DiscoveryAndFavoritesTests: XCTestCase {
    @MainActor
    func testRecentConnectionDoesNotTrustReassignedAddress() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = FavoritesStore(storageURL: url)
        let tv = DiscoveredDevice(id: "known", roomName: "TV", host: "127.0.0.1", port: 9870)
        store.rememberConnection(tv)
        let registry = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: url))
        XCTAssertTrue(registry.devices.isEmpty && registry.offlineFavorites.isEmpty)
        for id in ["other", "", "known"] {
            await registry.probeMissing(activeID: nil) { _ in BootstrapProbeMetadata(device_id: id, room_name: "TV") }
            XCTAssertEqual(registry.devices.count, id == "known" ? 1 : 0)
        }
        XCTAssertFalse(registry.isFavorite("known"))
        registry.remove(deviceID: "known")
        XCTAssertTrue(FavoritesStore(storageURL: url).recentConnections.isEmpty)
    }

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
            "web_port": "9981",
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
        XCTAssertEqual(device.webPort, 9981)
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

    func testDeviceResolutionSpecParsingNormalizationAndPresetCapping() throws {
        let uhd = DeviceResolutionSpec.parse("3840x2160@60")
        XCTAssertEqual(uhd.width, 3840)
        XCTAssertEqual(uhd.height, 2160)
        XCTAssertEqual(uhd.refreshRateHz, 60)
        XCTAssertEqual(uhd.tierBadge, "4K")
        XCTAssertEqual(uhd.dimensionsText, "3840×2160")
        XCTAssertEqual(uhd.compactLabel, "4K · 3840×2160")
        XCTAssertTrue(uhd.supports4K)

        let qhd = DeviceResolutionSpec.parse(" 2560 × 1440 ")
        XCTAssertEqual(qhd.width, 2560)
        XCTAssertEqual(qhd.height, 1440)
        XCTAssertEqual(qhd.refreshRateHz, 60)
        XCTAssertEqual(qhd.tierBadge, "2K")
        XCTAssertEqual(qhd.compactLabel, "2K · 2560×1440")
        XCTAssertFalse(qhd.supports4K)

        let hd720 = DeviceResolutionSpec.parse("1280 X 720 @ 30")
        XCTAssertEqual(hd720.width, 1280)
        XCTAssertEqual(hd720.height, 720)
        XCTAssertEqual(hd720.refreshRateHz, 30)
        XCTAssertEqual(hd720.tierBadge, "720p")
        XCTAssertEqual(hd720.compactLabel, "720p · 1280×720")

        // Portrait dimensions normalize to landscape
        let portrait = DeviceResolutionSpec.parse("1080x1920@60")
        XCTAssertEqual(portrait.width, 1920)
        XCTAssertEqual(portrait.height, 1080)
        XCTAssertEqual(portrait.tierBadge, "1080p")

        // Non-standard resolution falls back to "\(height)p"
        let custom = DeviceResolutionSpec.parse("960x540")
        XCTAssertEqual(custom.tierBadge, "540p")
        XCTAssertEqual(custom.dimensionsText, "960×540")

        // Invalid / empty strings default safely to 1920x1080@60
        for bad in ["", "   ", "not-a-res", "0x0@60", "-100x720"] {
            let parsed = DeviceResolutionSpec.parse(bad)
            XCTAssertEqual(parsed, DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        }

        // Manual endpoint defaults conservatively to 1080p
        let endpoint = try QuickConnectResolver.resolve("192.168.1.99:9870")
        let manual = DiscoveredDevice.manual(from: endpoint)
        XCTAssertEqual(manual.maxResolution, "1920x1080@60")
        XCTAssertFalse(manual.resolutionSpec.supports4K)

        // Preset support & clamping
        let tv1080 = DiscoveredDevice(id: "tv-1080", roomName: "1080p TV", host: "192.168.1.21", maxResolution: "1920x1080@60")
        let tv4k = DiscoveredDevice(id: "tv-4k", roomName: "4K TV", host: "192.168.1.22", maxResolution: "3840x2160@60")

        XCTAssertEqual(VirtualDisplayPreset.supportedPresets(for: tv1080), [.hd1080p60])
        XCTAssertEqual(VirtualDisplayPreset.uhd4KHiDPI.clamped(to: tv1080), .hd1080p60)
        XCTAssertEqual(VirtualDisplayPreset.supportedPresets(for: tv4k), VirtualDisplayPreset.allCases)
        XCTAssertEqual(VirtualDisplayPreset.uhd4KHiDPI.clamped(to: tv4k), .uhd4KHiDPI)

        XCTAssertEqual(MirrorResolutionPreset.supportedPresets(for: tv1080), [.hd1080p])
        XCTAssertEqual(MirrorResolutionPreset.uhd4K.clamped(to: tv1080), .hd1080p)
        XCTAssertEqual(MirrorResolutionPreset.supportedPresets(for: tv4k), MirrorResolutionPreset.allCases)
        XCTAssertEqual(MirrorResolutionPreset.uhd4K.clamped(to: tv4k), .uhd4K)

        XCTAssertTrue(StreamQualityTier.high.detailDescription(maxWidth: 1920, maxHeight: 1080).contains("1080p 约 16 Mbps"))
        XCTAssertTrue(StreamQualityTier.ultra.detailDescription(maxWidth: 2560, maxHeight: 1440).contains("2K 约 35 Mbps"))
        XCTAssertTrue(StreamQualityTier.high.detailDescription.contains("4K 约 36 Mbps"))
    }

    func testFavoriteDeviceRecordLegacyJSONDecodingAndMaxResolutionPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-legacy-fav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Legacy favorites.json missing maxResolution field must decode without dropping favorites
        let legacyJSON = """
        {
          "ids": ["qs-legacy-1"],
          "records": {
            "qs-legacy-1": {
              "id": "qs-legacy-1",
              "roomName": "旧版会议室",
              "organizationName": "Legacy",
              "host": "192.168.1.40",
              "port": 9870,
              "lastSeenAt": 0
            }
          }
        }
        """
        let favURL = tempDir.appendingPathComponent("favorites.json")
        try Data(legacyJSON.utf8).write(to: favURL)

        let store = FavoritesStore(storageURL: favURL)
        XCTAssertTrue(store.isFavorite(deviceID: "qs-legacy-1"))
        let legacyRecord = try XCTUnwrap(store.record(forDeviceID: "qs-legacy-1"))
        XCTAssertEqual(legacyRecord.maxResolution, "1920x1080@60")
        XCTAssertEqual(legacyRecord.resolutionSpec.compactLabel, "1080p · 1920×1080")
        XCTAssertEqual(legacyRecord.toDiscoveredDevice().maxResolution, "1920x1080@60")

        // Updating metadata with a 4K device persists maxResolution across reload
        let tv4K = DiscoveredDevice(
            id: "qs-legacy-1",
            roomName: "旧版会议室",
            organizationName: "Legacy",
            host: "192.168.1.40",
            port: 9870,
            maxResolution: "3840x2160@60"
        )
        store.updateMetadata(for: tv4K)

        let reloaded = FavoritesStore(storageURL: favURL)
        let updatedRecord = try XCTUnwrap(reloaded.record(forDeviceID: "qs-legacy-1"))
        XCTAssertEqual(updatedRecord.maxResolution, "3840x2160@60")
        XCTAssertEqual(updatedRecord.resolutionSpec.compactLabel, "4K · 3840×2160")
        XCTAssertEqual(updatedRecord.toDiscoveredDevice().maxResolution, "3840x2160@60")
    }

    @MainActor
    func testFindDeviceMatchingPrefersOnlineAndFallsBackToOfflineFavorite() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-find-match-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favorites = FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        let registry = DeviceDiscoveryRegistry(favorites: favorites)

        let tv = DiscoveredDevice(
            id: "qs-match-1",
            roomName: "玉兰会议室",
            host: "192.168.1.66",
            port: 9870,
            maxResolution: "1920x1080@60"
        )
        registry.upsert(tv)
        registry.toggleFavorite(deviceID: tv.id)

        // Online match returns the online device
        let matchedOnline = registry.findDeviceMatching(host: "192.168.1.66", port: 9870)
        XCTAssertEqual(matchedOnline?.id, "qs-match-1")
        XCTAssertEqual(matchedOnline?.maxResolution, "1920x1080@60")

        // When TV goes offline, findDeviceMatching falls back to offline favorite with persisted maxResolution
        registry.remove(deviceID: tv.id)
        XCTAssertTrue(registry.devices.isEmpty)
        let matchedOffline = registry.findDeviceMatching(host: "192.168.1.66", port: 9870)
        XCTAssertEqual(matchedOffline?.id, "qs-match-1")
        XCTAssertEqual(matchedOffline?.roomName, "玉兰会议室")
        XCTAssertEqual(matchedOffline?.maxResolution, "1920x1080@60")

        // Unmatched host or port returns nil
        XCTAssertNil(registry.findDeviceMatching(host: "192.168.1.66", port: 9871))
        XCTAssertNil(registry.findDeviceMatching(host: "192.168.1.77", port: 9870))
    }

    @MainActor
    func testManualDirectConnectDevicePersistsAcrossRestartWithoutStarring() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-manual-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let store1 = FavoritesStore(storageURL: favURL)
        let registry1 = DeviceDiscoveryRegistry(favorites: store1)

        let endpoint = try QuickConnectResolver.resolve("192.168.8.88:9870")
        let manual = DiscoveredDevice(
            id: "qs-manual-88",
            roomName: "808 梧桐会议室",
            organizationName: "IP 直连",
            host: endpoint.host,
            port: endpoint.port,
            maxResolution: "3840x2160@30"
        )

        registry1.upsertManualDevice(manual)
        XCTAssertEqual(registry1.devices.count, 1)
        XCTAssertFalse(store1.isFavorite(deviceID: manual.id))
        XCTAssertTrue(store1.isManualDevice(deviceID: manual.id))

        // Re-initialize without mDNS: manual device MUST survive restart
        let store2 = FavoritesStore(storageURL: favURL)
        let registry2 = DeviceDiscoveryRegistry(favorites: store2)
        XCTAssertEqual(registry2.devices.count, 1)
        XCTAssertEqual(registry2.devices.first?.id, "qs-manual-88")
        XCTAssertEqual(registry2.devices.first?.roomName, "808 梧桐会议室")
        XCTAssertEqual(registry2.devices.first?.host, "192.168.8.88")
        XCTAssertEqual(registry2.devices.first?.port, 9870)
        XCTAssertEqual(registry2.devices.first?.maxResolution, "3840x2160@30")
        XCTAssertEqual(registry2.resolveLockedDevice(id: "qs-manual-88")?.host, "192.168.8.88")
        XCTAssertTrue(registry2.offlineFavorites.isEmpty)
    }

    @MainActor
    func testStarringThenUnstarringManualDevicePreservesManualHistoryAcrossRestarts() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-manual-unstar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let store1 = FavoritesStore(storageURL: favURL)
        let registry1 = DeviceDiscoveryRegistry(favorites: store1)

        let manual = DiscoveredDevice(
            id: "qs-manual-99",
            roomName: "909 银杏厅",
            organizationName: "快连码直连",
            host: "10.0.0.99",
            port: 9870,
            maxResolution: "1920x1080@60"
        )
        registry1.upsertManualDevice(manual)

        // Star then unstar the manual device
        registry1.toggleFavorite(deviceID: manual.id)
        XCTAssertTrue(registry1.isFavorite(manual.id))
        registry1.toggleFavorite(deviceID: manual.id)
        XCTAssertFalse(registry1.isFavorite(manual.id))
        XCTAssertTrue(store1.isManualDevice(deviceID: manual.id))
        XCTAssertEqual(registry1.devices.map(\.id), ["qs-manual-99"])

        // Reload from disk -> manual device MUST still be preserved!
        let store2 = FavoritesStore(storageURL: favURL)
        let registry2 = DeviceDiscoveryRegistry(favorites: store2)
        XCTAssertFalse(registry2.isFavorite("qs-manual-99"))
        XCTAssertTrue(store2.isManualDevice(deviceID: "qs-manual-99"))
        XCTAssertEqual(registry2.devices.map(\.id), ["qs-manual-99"])
        XCTAssertEqual(registry2.devices.first?.host, "10.0.0.99")
        XCTAssertEqual(registry2.devices.first?.roomName, "909 银杏厅")

        // Bonjour discovery and subsequent removal must NOT drop a persisted manual device
        registry2.upsertBonjourDevice(manual, serviceKey: "svc-99._quickscreen._tcp.local.@en0")
        registry2.removeBonjourService(serviceKey: "svc-99._quickscreen._tcp.local.@en0")
        XCTAssertEqual(registry2.devices.map(\.id), ["qs-manual-99"])
    }

    func testBootstrapProbeMetadataUsesMaxResAndNeverDerivesFromWallpaperDimensions() throws {
        let endpoint = try QuickConnectResolver.resolve("192.168.1.55:9870")

        // 1. 4K wallpaper with 1080p decode limit -> MUST honor max_res (1920x1080@60)
        let box1080 = BootstrapProbeMetadata(
            device_id: "tv-1080-box",
            room_name: "1080p 电视盒",
            max_res: "1920x1080@60",
            max_wallpaper_width: 3840,
            max_wallpaper_height: 2160
        )
        let resolved1080 = BootstrapProbeMetadata.resolveProbedDevice(from: box1080, endpoint: endpoint)
        XCTAssertEqual(resolved1080.id, "tv-1080-box")
        XCTAssertEqual(resolved1080.roomName, "1080p 电视盒")
        XCTAssertEqual(resolved1080.maxResolution, "1920x1080@60")
        XCTAssertFalse(resolved1080.resolutionSpec.supports4K)

        // 2. 4K@30 max_res -> preserves 3840x2160@30
        let box4K30 = BootstrapProbeMetadata(
            device_id: "tv-4k30-box",
            room_name: "4K30 会议电视",
            max_res: "3840x2160@30",
            max_wallpaper_width: 1920,
            max_wallpaper_height: 1080
        )
        let resolved4K30 = BootstrapProbeMetadata.resolveProbedDevice(from: box4K30, endpoint: endpoint)
        XCTAssertEqual(resolved4K30.maxResolution, "3840x2160@30")
        XCTAssertEqual(resolved4K30.resolutionSpec.refreshRateHz, 30)
        XCTAssertTrue(resolved4K30.resolutionSpec.supports4K)

        // 3. Missing/empty max_res with 4K wallpaper -> defaults conservatively to 1920x1080@60 (NEVER wallpaper dims!)
        let legacyWallpaperOnly = BootstrapProbeMetadata(
            device_id: "tv-legacy",
            room_name: "旧版电视",
            max_res: nil,
            max_wallpaper_width: 3840,
            max_wallpaper_height: 2160
        )
        let resolvedLegacy = BootstrapProbeMetadata.resolveProbedDevice(from: legacyWallpaperOnly, endpoint: endpoint)
        XCTAssertEqual(resolvedLegacy.maxResolution, "1920x1080@60")
        XCTAssertFalse(resolvedLegacy.resolutionSpec.supports4K)
    }

    @MainActor
    func testToggleFavoriteImmediatelyNotifiesObservationTrackingForSingleOnlineDevice() throws {
        final class ChangeFlag: @unchecked Sendable {
            var didFire = false
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-fav-obs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempURL = tempDir.appendingPathComponent("favorites.json")
        let registry = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: tempURL))
        let device = DiscoveredDevice(
            id: "qs-single-tv",
            roomName: "唯一会议室",
            organizationName: "HQ",
            host: "192.168.1.70",
            port: 9870
        )
        registry.upsert(device)
        XCTAssertFalse(registry.isFavorite(device.id))
        XCTAssertTrue(registry.starredDeviceIDs.isEmpty)

        let starChangeFlag = ChangeFlag()
        withObservationTracking {
            _ = registry.isFavorite(device.id)
        } onChange: {
            starChangeFlag.didFire = true
        }
        registry.toggleFavorite(deviceID: device.id)
        XCTAssertTrue(starChangeFlag.didFire)
        XCTAssertTrue(registry.isFavorite(device.id))
        XCTAssertEqual(registry.starredDeviceIDs, [device.id])

        let unstarChangeFlag = ChangeFlag()
        withObservationTracking {
            _ = registry.isFavorite(device.id)
        } onChange: {
            unstarChangeFlag.didFire = true
        }
        registry.toggleFavorite(deviceID: device.id)
        XCTAssertTrue(unstarChangeFlag.didFire)
        XCTAssertFalse(registry.isFavorite(device.id))
        XCTAssertTrue(registry.starredDeviceIDs.isEmpty)
    }

    func testA4CodecCapabilitiesParsingFromBonjourBootstrapAndFavoritesPersistence() throws {
        // 1. Bonjour TXT codec_caps parsing
        let txt: [String: String] = [
            "v": "1",
            "id": "qs-a4-tv",
            "room": "非对称解码电视",
            "codecs": "h265,h264",
            "max_res": "3840x2160@60",
            "codec_caps": "h265:1920x1080@60,h264:3840x2160@60"
        ]
        let bonjourDevice = try DiscoveredDevice.fromBonjour(
            instanceName: "非对称解码电视",
            host: "192.168.1.90",
            port: 9870,
            txtRecord: txt
        )
        XCTAssertEqual(bonjourDevice.codecCapabilities, "h265:1920x1080@60,h264:3840x2160@60")
        XCTAssertEqual(bonjourDevice.parsedCodecCapabilities[.h265], DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(bonjourDevice.parsedCodecCapabilities[.h264], DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))
        XCTAssertEqual(bonjourDevice.resolutionSpec, DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))
        XCTAssertEqual(bonjourDevice.preferredCodecs(forWidth: 3840, height: 2160), [.h264, .h265])
        XCTAssertEqual(bonjourDevice.preferredCodecs(forWidth: 1920, height: 1080), [.h265, .h264])

        // 2. BootstrapProbeMetadata codec_caps parsing
        let endpoint = try QuickConnectResolver.resolve("192.168.1.91:9870")
        let probe = BootstrapProbeMetadata(
            device_id: "qs-a4-probe",
            room_name: "探测非对称电视",
            max_res: "3840x2160@30",
            codec_caps: "h265:3840x2160@30,h264:1920x1080@60"
        )
        let probed = BootstrapProbeMetadata.resolveProbedDevice(from: probe, endpoint: endpoint)
        XCTAssertEqual(probed.codecCapabilities, "h265:3840x2160@30,h264:1920x1080@60")
        XCTAssertEqual(probed.resolutionSpec(for: .h265), DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 30))
        XCTAssertEqual(probed.resolutionSpec(for: .h264), DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(probed.preferredCodecs(forWidth: 3840, height: 2160), [.h265, .h264])

        // 3. FavoritesStore persistence & backward-compatible decoding of codecCapabilities
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-a4-fav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let store1 = FavoritesStore(storageURL: favURL)
        store1.upsertManualDevice(bonjourDevice)

        let store2 = FavoritesStore(storageURL: favURL)
        let reloadedRecord = try XCTUnwrap(store2.record(forDeviceID: bonjourDevice.id))
        XCTAssertEqual(reloadedRecord.codecCapabilities, "h265:1920x1080@60,h264:3840x2160@60")
        XCTAssertEqual(reloadedRecord.toDiscoveredDevice().preferredCodecs(forWidth: 3840, height: 2160), [.h264, .h265])

        // Legacy DiscoveredDevice JSON without codecCapabilities decodes cleanly
        let legacyDeviceJSON = """
        {
          "id": "qs-legacy-dev",
          "roomName": "旧版设备",
          "organizationName": "",
          "host": "192.168.1.95",
          "port": 9870,
          "supportedCodecs": ["h265", "h264"],
          "maxResolution": "1920x1080@60",
          "requiresPin": false,
          "isBusy": false,
          "preemptionPolicy": "last",
          "appVersion": "1.0.0"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(DiscoveredDevice.self, from: Data(legacyDeviceJSON.utf8))
        XCTAssertEqual(decodedLegacy.codecCapabilities, "")
        XCTAssertEqual(decodedLegacy.resolutionSpec, DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
    }

    func testS1CodecIntersectionResolutionSpecIfSupportedAndAllFourScenarios() throws {
        // 1. AVC-only TV (declared [.h264] + codec_caps only h264)
        let avcOnly = DiscoveredDevice(
            id: "tv-avc",
            roomName: "AVC Only",
            host: "192.168.1.10",
            port: 9870,
            supportedCodecs: [.h264],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h264:3840x2160@60"
        )
        XCTAssertEqual(avcOnly.effectiveSupportedCodecs, [.h264])
        XCTAssertNil(avcOnly.resolutionSpecIfSupported(for: .h265))
        XCTAssertEqual(avcOnly.resolutionSpecIfSupported(for: .h264), DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))
        XCTAssertEqual(avcOnly.preferredCodecs(forWidth: 3840, height: 2160), [.h264])
        XCTAssertEqual(avcOnly.preferredCodecs(forWidth: 1920, height: 1080), [.h264])

        // Even if supportedCodecs defaulted to [.h265, .h264], non-empty codec_caps omitting h265 intersects to [.h264]
        let avcFromCapsOnly = DiscoveredDevice(
            id: "tv-avc-caps",
            roomName: "AVC Caps Only",
            host: "192.168.1.11",
            port: 9870,
            supportedCodecs: [.h265, .h264],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h264:3840x2160@60"
        )
        XCTAssertEqual(avcFromCapsOnly.effectiveSupportedCodecs, [.h264])
        XCTAssertNil(avcFromCapsOnly.resolutionSpecIfSupported(for: .h265))
        XCTAssertEqual(avcFromCapsOnly.preferredCodecs(forWidth: 3840, height: 2160), [.h264])

        // 2. HEVC-only TV
        let hevcOnly = DiscoveredDevice(
            id: "tv-hevc",
            roomName: "HEVC Only",
            host: "192.168.1.12",
            port: 9870,
            supportedCodecs: [.h265],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h265:3840x2160@60"
        )
        XCTAssertEqual(hevcOnly.effectiveSupportedCodecs, [.h265])
        XCTAssertNil(hevcOnly.resolutionSpecIfSupported(for: .h264))
        XCTAssertEqual(hevcOnly.resolutionSpecIfSupported(for: .h265), DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))
        XCTAssertEqual(hevcOnly.preferredCodecs(forWidth: 1920, height: 1080, hardwareHEVC: false), [.h265])
        XCTAssertEqual(hevcOnly.preferredCodecs(forWidth: 3840, height: 2160), [.h265])

        // 3. Dual codec asymmetric caps
        let dualAsym = DiscoveredDevice(
            id: "tv-dual",
            roomName: "Dual Asym",
            host: "192.168.1.13",
            port: 9870,
            supportedCodecs: [.h265, .h264],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h265:1920x1080@60,h264:3840x2160@60"
        )
        XCTAssertEqual(dualAsym.effectiveSupportedCodecs, [.h265, .h264])
        XCTAssertEqual(dualAsym.preferredCodecs(forWidth: 1920, height: 1080, hardwareHEVC: false), [.h264, .h265])
        XCTAssertEqual(dualAsym.preferredCodecs(forWidth: 3840, height: 2160), [.h264, .h265])
        XCTAssertEqual(dualAsym.preferredCodecs(forWidth: 1920, height: 1080), [.h265, .h264])

        // 4. Legacy TV without codec_caps falls back to maxResolution ONLY for effectiveSupportedCodecs
        let legacyDual = DiscoveredDevice(
            id: "tv-legacy-dual",
            roomName: "Legacy Dual",
            host: "192.168.1.14",
            port: 9870,
            supportedCodecs: [.h265, .h264],
            maxResolution: "1920x1080@60",
            codecCapabilities: ""
        )
        XCTAssertEqual(legacyDual.effectiveSupportedCodecs, [.h265, .h264])
        XCTAssertEqual(legacyDual.resolutionSpecIfSupported(for: .h265), DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(legacyDual.resolutionSpecIfSupported(for: .h264), DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(legacyDual.preferredCodecs(forWidth: 1920, height: 1080, hardwareHEVC: false), [.h264, .h265])
        XCTAssertEqual(legacyDual.preferredCodecs(forWidth: 1920, height: 1080), [.h265, .h264])

        let legacyAVC = DiscoveredDevice(
            id: "tv-legacy-avc",
            roomName: "Legacy AVC",
            host: "192.168.1.15",
            port: 9870,
            supportedCodecs: [.h264],
            maxResolution: "1920x1080@60",
            codecCapabilities: ""
        )
        XCTAssertEqual(legacyAVC.effectiveSupportedCodecs, [.h264])
        XCTAssertNil(legacyAVC.resolutionSpecIfSupported(for: .h265))
        XCTAssertEqual(legacyAVC.resolutionSpecIfSupported(for: .h264), DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(legacyAVC.preferredCodecs(forWidth: 1920, height: 1080), [.h264])

        // 5. BootstrapProbeMetadata decodes supported_codecs JSON and carries it into DiscoveredDevice
        let probeJSON = """
        {
          "device_id": "tv-bootstrap-avc",
          "room_name": "Bootstrap AVC TV",
          "max_res": "3840x2160@60",
          "codec_caps": "h264:3840x2160@60",
          "supported_codecs": ["h264"]
        }
        """
        let decodedProbe = try JSONDecoder().decode(BootstrapProbeMetadata.self, from: Data(probeJSON.utf8))
        XCTAssertEqual(decodedProbe.supported_codecs, ["h264"])
        let endpoint = try QuickConnectResolver.resolve("192.168.1.16:9870")
        let probedDevice = BootstrapProbeMetadata.resolveProbedDevice(from: decodedProbe, endpoint: endpoint)
        XCTAssertEqual(probedDevice.supportedCodecs, [.h264])
        XCTAssertEqual(probedDevice.effectiveSupportedCodecs, [.h264])
        XCTAssertEqual(probedDevice.preferredCodecs(forWidth: 3840, height: 2160), [.h264])
    }

    @MainActor
    func testUnicastProbedDevicePromotesOfflineFavoriteAndRespectsBonjourReferenceOnRemoval() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-unicast-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let favorites = FavoritesStore(storageURL: favURL)
        let registry = DeviceDiscoveryRegistry(favorites: favorites)

        let tv = DiscoveredDevice(
            id: "qs-27038d20",
            roomName: "海棠会议室",
            organizationName: "Wujie Studio",
            host: "192.168.1.88",
            port: 9870,
            maxResolution: "3840x2160@60"
        )
        registry.upsert(tv)
        registry.toggleFavorite(deviceID: tv.id)
        registry.remove(deviceID: tv.id)

        // Starts offline in offlineFavorites
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.map(\.id), ["qs-27038d20"])
        XCTAssertTrue(registry.unicastProbedIDs.isEmpty)
        XCTAssertFalse(registry.hasActiveBonjourService(forDeviceID: "qs-27038d20"))

        // Unicast probe promotes offline favorite into online devices and empties offlineFavorites
        registry.upsertUnicastProbedDevice(tv)
        XCTAssertEqual(registry.devices.map(\.id), ["qs-27038d20"])
        XCTAssertTrue(registry.offlineFavorites.isEmpty)
        XCTAssertEqual(registry.unicastProbedIDs, ["qs-27038d20"])

        // When NO active Bonjour service references it, removeUnicastProbedDevice demotes it back to offlineFavorites
        registry.removeUnicastProbedDevice(deviceID: tv.id)
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.map(\.id), ["qs-27038d20"])
        XCTAssertTrue(registry.unicastProbedIDs.isEmpty)

        // When Bonjour IS active, removeUnicastProbedDevice keeps it online
        registry.upsertUnicastProbedDevice(tv)
        registry.upsertBonjourDevice(tv, serviceKey: "haitang._quickscreen._tcp.local.@en0")
        XCTAssertTrue(registry.hasActiveBonjourService(forDeviceID: tv.id))
        registry.removeUnicastProbedDevice(deviceID: tv.id)
        XCTAssertTrue(registry.unicastProbedIDs.isEmpty)
        XCTAssertEqual(registry.devices.map(\.id), ["qs-27038d20"])
        XCTAssertTrue(registry.offlineFavorites.isEmpty)

        // Once Bonjour also goes away (with unicastProbedIDs empty), device demotes back to offlineFavorites
        registry.removeBonjourService(serviceKey: "haitang._quickscreen._tcp.local.@en0")
        XCTAssertFalse(registry.hasActiveBonjourService(forDeviceID: tv.id))
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.map(\.id), ["qs-27038d20"])
    }

    func testBootstrapProbeResolveProbedFavoriteDevicePreservesOrgAndMapsCastStateAndVersion() throws {
        let record = FavoriteDeviceRecord(
            id: "qs-fav-org",
            roomName: "紫荆会议室",
            organizationName: "Wujie Studio",
            host: "192.168.1.90",
            port: 9870,
            maxResolution: "3840x2160@60"
        )

        // 1. Busy state + explicit version + nil device_id falls back to record.id & preserves organizationName
        let busyJSON = """
        {
          "room_name": "紫荆会议室 Pro",
          "max_res": "3840x2160@60",
          "codec_caps": "h265:3840x2160@60,h264:1920x1080@60",
          "supported_codecs": ["h265", "h264"],
          "cast_state": "STREAMING",
          "app_version": "1.2.3"
        }
        """
        let busyParsed = try JSONDecoder().decode(BootstrapProbeMetadata.self, from: Data(busyJSON.utf8))
        let busyDevice = BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: busyParsed, record: record)
        XCTAssertEqual(busyDevice.id, "qs-fav-org")
        XCTAssertEqual(busyDevice.roomName, "紫荆会议室 Pro")
        XCTAssertEqual(busyDevice.organizationName, "Wujie Studio")
        XCTAssertEqual(busyDevice.host, "192.168.1.90")
        XCTAssertEqual(busyDevice.port, 9870)
        XCTAssertEqual(busyDevice.maxResolution, "3840x2160@60")
        XCTAssertEqual(busyDevice.codecCapabilities, "h265:3840x2160@60,h264:1920x1080@60")
        XCTAssertTrue(busyDevice.isBusy)
        XCTAssertEqual(busyDevice.appVersion, "1.2.3")

        // 2. IDLE state (case-insensitive) + missing app_version -> isBusy == false, appVersion == "1.0.0"
        let idleParsed = BootstrapProbeMetadata(
            device_id: "qs-fav-org",
            room_name: "紫荆会议室",
            max_res: "1920x1080@60",
            cast_state: "idle",
            app_version: nil
        )
        let idleDevice = BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: idleParsed, record: record)
        XCTAssertEqual(idleDevice.organizationName, "Wujie Studio")
        XCTAssertFalse(idleDevice.isBusy)
        XCTAssertEqual(idleDevice.appVersion, "1.0.0")

        // 3. nil cast_state -> isBusy == false
        let nilStateParsed = BootstrapProbeMetadata(
            device_id: "qs-fav-org",
            room_name: "紫荆会议室",
            max_res: "1920x1080@60"
        )
        let nilStateDevice = BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: nilStateParsed, record: record)
        XCTAssertFalse(nilStateDevice.isBusy)
    }

    @MainActor
    func testConnectIntentCoordinatorPromotesReachableOfflineFavoriteOnlyOnSuccessfulConnect() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-coord-promote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favorites = FavoritesStore(storageURL: tempDir.appendingPathComponent("favorites.json"))
        let registry = DeviceDiscoveryRegistry(favorites: favorites)
        let tv = DiscoveredDevice(
            id: "qs-offline-retry",
            roomName: "银杏厅",
            organizationName: "HQ",
            host: "192.168.1.99",
            port: 9870,
            maxResolution: "1920x1080@60"
        )
        registry.upsert(tv)
        registry.toggleFavorite(deviceID: tv.id)
        registry.remove(deviceID: tv.id)
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.map(\.id), ["qs-offline-retry"])

        let transport = StubFavoriteConnectTransport()
        let certStore = TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("certs.json"))
        let controller = CastController(
            virtualDisplay: StubFavoriteVirtualDisplay(),
            screenCapturer: StubFavoriteScreenCapturer(),
            audioCapturer: StubFavoriteAudioCapturer(),
            transport: transport,
            certStore: certStore,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 1, name: "Built-in", width: 1920, height: 1080, isMain: true)]
            },
            shareableWindowsProvider: { [] }
        )
        controller.selectedMode = .mirror
        controller.audioToTVEnabled = false

        let coordinator = ConnectIntentCoordinator(
            discovery: registry,
            castController: controller,
            probeBootstrap: { _ in nil }
        )

        // 1. Failing connect falls back to .idle -> MUST NOT promote offline favorite into devices
        transport.shouldFailConnect = true
        await coordinator.connect(to: tv)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.offlineFavorites.map(\.id), ["qs-offline-retry"])
        XCTAssertTrue(registry.unicastProbedIDs.isEmpty)

        // 2. Reachable connect reaches .streaming -> promotes offline favorite into discovery.devices
        transport.shouldFailConnect = false
        await coordinator.connect(to: tv)
        if case .streaming(let session) = controller.state {
            XCTAssertEqual(session.device.id, "qs-offline-retry")
        } else {
            XCTFail("Expected .streaming state, got \(controller.state)")
        }
        XCTAssertEqual(registry.devices.map(\.id), ["qs-offline-retry"])
        XCTAssertTrue(registry.offlineFavorites.isEmpty)
        XCTAssertEqual(registry.unicastProbedIDs, ["qs-offline-retry"])

        await coordinator.disconnect()
    }
}

private final class StubFavoriteVirtualDisplay: VirtualDisplayManaging, @unchecked Sendable {
    var activeDisplay: VirtualDisplayHandle?
    func createDisplay(forDeviceID deviceID: String, name: String, preset: VirtualDisplayPreset) throws -> VirtualDisplayHandle {
        let handle = VirtualDisplayHandle(displayID: 9101, serialNumber: 1, deviceID: deviceID, preset: preset)
        activeDisplay = handle
        return handle
    }
    func updatePreset(_ preset: VirtualDisplayPreset) throws {}
    func destroyDisplay() { activeDisplay = nil }
}

private final class StubFavoriteScreenCapturer: ScreenCapturing, @unchecked Sendable {
    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {}
    func requestKeyFrame() {}
    func stopCapture() async {}
}

private final class StubFavoriteAudioCapturer: AudioCapturing, @unchecked Sendable {
    func startCapture(
        scope: AudioCaptureScope,
        muteLocalOutput: Bool,
        onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) async throws {}
    func updateMuteLocalOutput(_ muted: Bool) throws {}
    func stopCapture() {}
}

private final class StubFavoriteConnectTransport: CastTransporting, @unchecked Sendable {
    var shouldFailConnect = false

    func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome {
        if shouldFailConnect {
            throw TransportError.connectionFailed("unreachable")
        }
        return .welcome(SessionWelcome(
            sessionID: "sess-fav-1",
            sessionToken: "tok-fav-1",
            selectedCodec: .h264,
            udpMediaPort: 9871,
            initialBitrateKbps: 16_000
        ))
    }

    func submitPin(_ pin: String) async throws -> SessionWelcome {
        throw TransportError.invalidPin
    }

    func resumeSession(device: DiscoveredDevice, sessionID: String, sessionToken: String) async throws -> SessionResumeOK {
        SessionResumeOK(udpMediaPort: 9871)
    }

    func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {}
    func sendSetAudio(enabled: Bool) async throws {}
    func sendVideoFrame(_ frame: EncodedVideoFrame) async {}
    func sendAudioPacket(_ packet: EncodedAudioPacket) async {}
    func disconnect(reason: DisconnectReason) async {}
}
