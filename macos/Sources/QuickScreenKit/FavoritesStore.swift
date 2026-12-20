import Foundation

public struct FavoriteDeviceRecord: Sendable, Equatable, Identifiable, Hashable, Codable {
    public let id: String
    public var roomName: String
    public var organizationName: String
    public var host: String
    public var port: UInt16
    public var webPort: UInt16?
    public var maxResolution: String
    public var codecCapabilities: String
    public var lastSeenAt: Date

    private enum CodingKeys: String, CodingKey {
        case id
        case roomName
        case organizationName
        case host
        case port
        case webPort
        case maxResolution
        case codecCapabilities
        case lastSeenAt
    }

    public init(
        id: String,
        roomName: String,
        organizationName: String = "",
        host: String,
        port: UInt16 = QuickScreenDefaults.controlPort,
        webPort: UInt16? = nil,
        maxResolution: String = "1920x1080@60",
        codecCapabilities: String = "",
        lastSeenAt: Date = Date()
    ) {
        self.id = id
        self.roomName = roomName
        self.organizationName = organizationName
        self.host = host
        self.port = port
        self.webPort = webPort
        self.maxResolution = maxResolution
        self.codecCapabilities = codecCapabilities
        self.lastSeenAt = lastSeenAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.roomName = try container.decode(String.self, forKey: .roomName)
        self.organizationName = try container.decodeIfPresent(String.self, forKey: .organizationName) ?? ""
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(UInt16.self, forKey: .port)
        self.webPort = try container.decodeIfPresent(UInt16.self, forKey: .webPort)
        self.maxResolution = try container.decodeIfPresent(String.self, forKey: .maxResolution) ?? "1920x1080@60"
        self.codecCapabilities = try container.decodeIfPresent(String.self, forKey: .codecCapabilities) ?? ""
        self.lastSeenAt = try container.decodeIfPresent(Date.self, forKey: .lastSeenAt) ?? Date()
    }

    public var resolutionSpec: DeviceResolutionSpec {
        toDiscoveredDevice().resolutionSpec
    }

    public func toDiscoveredDevice() -> DiscoveredDevice {
        DiscoveredDevice(
            id: id,
            roomName: roomName,
            organizationName: organizationName,
            host: host,
            port: port,
            webPort: webPort,
            maxResolution: maxResolution,
            codecCapabilities: codecCapabilities
        )
    }
}

public final class FavoritesStore: @unchecked Sendable {
    private struct PersistedPayload: Codable {
        var ids: [String]
        var records: [String: FavoriteDeviceRecord]
        var recent: [FavoriteDeviceRecord]? = nil
        var manualIDs: [String]?
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var favorites: Set<String>
    private var recent: [FavoriteDeviceRecord]
    private var manualDevices: Set<String>
    private var records: [String: FavoriteDeviceRecord]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageURL = appSupport
                .appendingPathComponent("QuickScreen", isDirectory: true)
                .appendingPathComponent("favorites.json")
        }
        let loaded = Self.load(from: self.storageURL)
        self.favorites = loaded.ids
        self.manualDevices = loaded.manualIDs
        self.recent = Array(loaded.recent.prefix(5))
        self.records = loaded.records
    }

    public var recentConnections: [FavoriteDeviceRecord] {
        lock.withLock { recent.filter { Date().timeIntervalSince($0.lastSeenAt) < 7 * 86400 } }
    }

    public func rememberConnection(_ device: DiscoveredDevice) {
        guard !device.id.isEmpty, !device.host.isEmpty else { return }
        lock.withLock {
            recent.removeAll { $0.id == device.id }
            recent.insert(FavoriteDeviceRecord(id: device.id, roomName: "", host: device.host,
                port: device.port, webPort: device.webPort, maxResolution: device.maxResolution,
                codecCapabilities: device.codecCapabilities), at: 0)
            recent = Array(recent.prefix(5))
            Self.save(makePayloadLocked(), to: storageURL)
        }
    }

    public var starredDeviceIDs: Set<String> {
        lock.withLock { favorites }
    }

    public var favoriteRecords: [FavoriteDeviceRecord] {
        lock.withLock {
            favorites.compactMap { records[$0] }
                .sorted { $0.roomName.localizedStandardCompare($1.roomName) == .orderedAscending }
        }
    }

    public var manualRecords: [FavoriteDeviceRecord] {
        lock.withLock {
            manualDevices.compactMap { records[$0] }
                .sorted { $0.roomName.localizedStandardCompare($1.roomName) == .orderedAscending }
        }
    }

    public func record(forDeviceID deviceID: String) -> FavoriteDeviceRecord? {
        lock.withLock { records[deviceID] }
    }

    public func isFavorite(deviceID: String) -> Bool {
        lock.withLock { favorites.contains(deviceID) }
    }

    public func isManualDevice(deviceID: String) -> Bool {
        lock.withLock { manualDevices.contains(deviceID) }
    }

    public func upsertManualDevice(_ device: DiscoveredDevice) {
        let (payload, url) = lock.withLock { () -> (PersistedPayload, URL) in
            manualDevices.insert(device.id)
            records[device.id] = FavoriteDeviceRecord(
                id: device.id,
                roomName: device.roomName,
                organizationName: device.organizationName,
                host: device.host,
                port: device.port,
                webPort: device.webPort,
                maxResolution: device.maxResolution,
                codecCapabilities: device.codecCapabilities,
                lastSeenAt: Date()
            )
            return (makePayloadLocked(), storageURL)
        }
        Self.save(payload, to: url)
    }

    public func removeManualDevice(deviceID: String) {
        let (shouldSave, payload, url) = lock.withLock { () -> (Bool, PersistedPayload, URL) in
            let count = recent.count
            recent.removeAll { $0.id == deviceID }
            guard manualDevices.remove(deviceID) != nil || count != recent.count else {
                return (false, PersistedPayload(ids: [], records: [:], manualIDs: nil), storageURL)
            }
            if !favorites.contains(deviceID) {
                records.removeValue(forKey: deviceID)
            }
            return (true, makePayloadLocked(), storageURL)
        }
        if shouldSave {
            Self.save(payload, to: url)
        }
    }

    public func updateMetadata(for device: DiscoveredDevice) {
        let (shouldSave, payload, url) = lock.withLock { () -> (Bool, PersistedPayload, URL) in
            guard favorites.contains(device.id) || manualDevices.contains(device.id) else {
                return (false, PersistedPayload(ids: [], records: [:], manualIDs: nil), storageURL)
            }
            records[device.id] = FavoriteDeviceRecord(
                id: device.id,
                roomName: device.roomName,
                organizationName: device.organizationName,
                host: device.host,
                port: device.port,
                webPort: device.webPort,
                maxResolution: device.maxResolution,
                codecCapabilities: device.codecCapabilities,
                lastSeenAt: Date()
            )
            return (true, makePayloadLocked(), storageURL)
        }
        if shouldSave {
            Self.save(payload, to: url)
        }
    }

    @discardableResult
    public func toggleFavorite(deviceID: String, device: DiscoveredDevice? = nil) -> Bool {
        let (nowStarred, payload, url) = lock.withLock { () -> (Bool, PersistedPayload, URL) in
            let starred: Bool
            if favorites.contains(deviceID) {
                favorites.remove(deviceID)
                if !manualDevices.contains(deviceID) {
                    records.removeValue(forKey: deviceID)
                }
                starred = false
            } else {
                favorites.insert(deviceID)
                if let device {
                    records[deviceID] = FavoriteDeviceRecord(
                        id: device.id,
                        roomName: device.roomName,
                        organizationName: device.organizationName,
                        host: device.host,
                        port: device.port,
                        webPort: device.webPort,
                        maxResolution: device.maxResolution,
                        codecCapabilities: device.codecCapabilities,
                        lastSeenAt: Date()
                    )
                }
                starred = true
            }
            return (starred, makePayloadLocked(), storageURL)
        }

        Self.save(payload, to: url)
        return nowStarred
    }

    private func makePayloadLocked() -> PersistedPayload {
        PersistedPayload(
            ids: Array(favorites).sorted(),
            records: records,
            recent: recent,
            manualIDs: Array(manualDevices).sorted()
        )
    }

    private static func load(from url: URL) -> (ids: Set<String>, manualIDs: Set<String>, records: [String: FavoriteDeviceRecord], recent: [FavoriteDeviceRecord]) {
        guard let data = try? Data(contentsOf: url) else {
            return ([], [], [:], [])
        }
        if let payload = try? JSONDecoder().decode(PersistedPayload.self, from: data) {
            return (Set(payload.ids), Set(payload.manualIDs ?? []), payload.records, payload.recent ?? [])
        }
        // Backward compatibility with v1.0 array-of-IDs format
        if let legacyIDs = try? JSONDecoder().decode([String].self, from: data) {
            return (Set(legacyIDs), [], [:], [])
        }
        return ([], [], [:], [])
    }

    private static func save(_ payload: PersistedPayload, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
