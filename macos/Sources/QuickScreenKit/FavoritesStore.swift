import Foundation

public struct FavoriteDeviceRecord: Sendable, Equatable, Identifiable, Hashable, Codable {
    public let id: String
    public var roomName: String
    public var organizationName: String
    public var host: String
    public var port: UInt16
    public var lastSeenAt: Date

    public init(
        id: String,
        roomName: String,
        organizationName: String = "",
        host: String,
        port: UInt16 = QuickScreenDefaults.controlPort,
        lastSeenAt: Date = Date()
    ) {
        self.id = id
        self.roomName = roomName
        self.organizationName = organizationName
        self.host = host
        self.port = port
        self.lastSeenAt = lastSeenAt
    }

    public func toDiscoveredDevice() -> DiscoveredDevice {
        DiscoveredDevice(
            id: id,
            roomName: roomName,
            organizationName: organizationName,
            host: host,
            port: port
        )
    }
}

public final class FavoritesStore: @unchecked Sendable {
    private struct PersistedPayload: Codable {
        var ids: [String]
        var records: [String: FavoriteDeviceRecord]
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var favorites: Set<String>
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
        self.records = loaded.records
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

    public func record(forDeviceID deviceID: String) -> FavoriteDeviceRecord? {
        lock.withLock { records[deviceID] }
    }

    public func isFavorite(deviceID: String) -> Bool {
        lock.withLock { favorites.contains(deviceID) }
    }

    public func updateMetadata(for device: DiscoveredDevice) {
        let (shouldSave, payload, url) = lock.withLock { () -> (Bool, PersistedPayload, URL) in
            guard favorites.contains(device.id) else {
                return (false, PersistedPayload(ids: [], records: [:]), storageURL)
            }
            records[device.id] = FavoriteDeviceRecord(
                id: device.id,
                roomName: device.roomName,
                organizationName: device.organizationName,
                host: device.host,
                port: device.port,
                lastSeenAt: Date()
            )
            return (true, PersistedPayload(ids: Array(favorites).sorted(), records: records), storageURL)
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
                records.removeValue(forKey: deviceID)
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
                        lastSeenAt: Date()
                    )
                }
                starred = true
            }
            return (starred, PersistedPayload(ids: Array(favorites).sorted(), records: records), storageURL)
        }

        Self.save(payload, to: url)
        return nowStarred
    }

    private static func load(from url: URL) -> (ids: Set<String>, records: [String: FavoriteDeviceRecord]) {
        guard let data = try? Data(contentsOf: url) else {
            return ([], [:])
        }
        if let payload = try? JSONDecoder().decode(PersistedPayload.self, from: data) {
            return (Set(payload.ids), payload.records)
        }
        // Backward compatibility with v1.0 array-of-IDs format
        if let legacyIDs = try? JSONDecoder().decode([String].self, from: data) {
            return (Set(legacyIDs), [:])
        }
        return ([], [:])
    }

    private static func save(_ payload: PersistedPayload, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
