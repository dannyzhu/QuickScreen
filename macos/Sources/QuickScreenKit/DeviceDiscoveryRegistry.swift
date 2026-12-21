import Foundation
import Network
import Observation

@MainActor
@Observable
public final class DeviceDiscoveryRegistry {
    public private(set) var devices: [DiscoveredDevice] = []
    public private(set) var offlineFavorites: [FavoriteDeviceRecord] = []
    public private(set) var starredDeviceIDs: Set<String> = []
    public private(set) var isScanning: Bool = false

    private let favorites: FavoritesStore
    private var deviceMap: [String: DiscoveredDevice] = [:]
    /// Maps stable Bonjour service identity (`name.type.domain`) to the resolved `DiscoveredDevice.id`
    /// so removals never accidentally delete a different device that happens to share a room name.
    private var serviceKeyToDeviceID: [String: String] = [:]
    private var unicastProbedDeviceIDs: Set<String> = []
    private var browser: NWBrowser?

    public var unicastProbedIDs: Set<String> {
        unicastProbedDeviceIDs
    }

    public func hasActiveBonjourService(forDeviceID deviceID: String) -> Bool {
        serviceKeyToDeviceID.values.contains(deviceID)
    }

    public init(favorites: FavoritesStore = FavoritesStore()) {
        self.favorites = favorites
        for record in favorites.manualRecords {
            deviceMap[record.id] = record.toDiscoveredDevice()
        }
        rebuildSortedList()
    }

    public func isFavorite(_ deviceID: String) -> Bool {
        starredDeviceIDs.contains(deviceID)
    }

    public func toggleFavorite(deviceID: String) {
        let device = deviceMap[deviceID]
        favorites.toggleFavorite(deviceID: deviceID, device: device)
        rebuildSortedList()
    }

    /// Resolves a locked target device ID from currently online devices.
    /// NEVER silently falls back to `devices.first` if the chosen device is offline.
    public func resolveLockedDevice(id: String?) -> DiscoveredDevice? {
        guard let id else { return nil }
        return deviceMap[id]
    }

    /// Finds an already-known device matching the given host and port.
    /// Prefers currently online devices, falling back to persisted offline favorites.
    public func findDeviceMatching(host: String, port: UInt16) -> DiscoveredDevice? {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let online = devices.first(where: { $0.host == normalizedHost && $0.port == port }) {
            return online
        }
        if let offline = offlineFavorites.first(where: { $0.host == normalizedHost && $0.port == port }) {
            return offline.toDiscoveredDevice()
        }
        return nil
    }

    private var own: DiscoveredDevice?

    public func isSelf(host: String, port: UInt16) -> Bool {
        guard let own, own.port == port else { return false }
        return host == own.host || ["127.0.0.1", "::1", "localhost"].contains(host)
    }

    public func excludeReceiver(_ endpoint: DiscoveredDevice?) {
        own = endpoint
        if let endpoint {
            deviceMap = deviceMap.filter { $0.key != endpoint.id && !isSelf(host: $0.value.host, port: $0.value.port) }
        }
        rebuildSortedList()
    }

    public func accepts(_ device: DiscoveredDevice) -> Bool {
        device.id != own?.id && !isSelf(host: device.host, port: device.port)
    }

    public func upsert(_ device: DiscoveredDevice) {
        guard accepts(device) else { return }
        deviceMap[device.id] = device
        favorites.updateMetadata(for: device)
        rebuildSortedList()
    }

    public func upsertManualDevice(_ device: DiscoveredDevice) {
        guard accepts(device) else { return }
        favorites.upsertManualDevice(device)
        upsert(device)
    }

    public func upsertBonjourDevice(_ device: DiscoveredDevice, serviceKey: String) {
        guard accepts(device) else { return }
        serviceKeyToDeviceID[serviceKey] = device.id
        upsert(device)
    }

    public func upsertUnicastProbedDevice(_ device: DiscoveredDevice) {
        guard accepts(device) else { return }
        unicastProbedDeviceIDs.insert(device.id)
        upsert(device)
    }

    public func removeUnicastProbedDevice(deviceID: String) {
        unicastProbedDeviceIDs.remove(deviceID)
        let stillReferencedByBonjour = serviceKeyToDeviceID.values.contains(deviceID)
        if !stillReferencedByBonjour && !favorites.isManualDevice(deviceID: deviceID) {
            deviceMap.removeValue(forKey: deviceID)
            rebuildSortedList()
        }
    }

    public func removeBonjourService(serviceKey: String) {
        guard let deviceID = serviceKeyToDeviceID.removeValue(forKey: serviceKey) else {
            return
        }
        // Only remove the device if no other active Bonjour service key still points to it
        let stillReferenced = serviceKeyToDeviceID.values.contains(deviceID)
        if !stillReferenced {
            if unicastProbedDeviceIDs.contains(deviceID) {
                return
            }
            if favorites.isManualDevice(deviceID: deviceID) {
                if let manualRecord = favorites.record(forDeviceID: deviceID) {
                    deviceMap[deviceID] = manualRecord.toDiscoveredDevice()
                }
            } else {
                deviceMap.removeValue(forKey: deviceID)
            }
            rebuildSortedList()
        }
    }

    public func remove(deviceID: String) {
        deviceMap.removeValue(forKey: deviceID)
        serviceKeyToDeviceID = serviceKeyToDeviceID.filter { $0.value != deviceID }
        unicastProbedDeviceIDs.remove(deviceID)
        favorites.removeManualDevice(deviceID: deviceID)
        rebuildSortedList()
    }

    /// Only a matching live bootstrap response can promote history to online.
    public func probeMissing(activeID: String?,
        fetch: @escaping @Sendable (FavoriteDeviceRecord) async -> BootstrapProbeMetadata?) async {
        var candidates = offlineFavorites
        for record in favorites.recentConnections where !candidates.contains(where: { $0.id == record.id }) {
            candidates.append(record)
        }
        candidates.removeAll { $0.id == activeID || deviceMap[$0.id] != nil }
        for start in stride(from: 0, to: candidates.count, by: 5) {
            if Task.isCancelled { return }
            await withTaskGroup(of: (FavoriteDeviceRecord, BootstrapProbeMetadata?).self) { group in
                for record in candidates.dropFirst(start).prefix(5) {
                    group.addTask { (record, await fetch(record)) }
                }
                for await (record, result) in group {
                    guard !Task.isCancelled, deviceMap[record.id] == nil, let result,
                          result.diagnostics_only != true, !record.id.isEmpty,
                          result.device_id?.trimmingCharacters(in: .whitespacesAndNewlines) == record.id else { continue }
                    upsertUnicastProbedDevice(BootstrapProbeMetadata.resolveProbedFavoriteDevice(from: result, record: record))
                }
            }
        }
    }

    public func startBonjourScan() {
        guard browser == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: QuickScreenDefaults.bonjourServiceType,
            domain: "local."
        )
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let nwBrowser = NWBrowser(for: descriptor, using: parameters)
        nwBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isScanning = true
                case .failed, .cancelled:
                    self.isScanning = false
                default:
                    break
                }
            }
        }
        nwBrowser.browseResultsChangedHandler = { [weak self] results, changes in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleBonjourChanges(results: results, changes: changes)
            }
        }
        nwBrowser.start(queue: DispatchQueue(label: "com.quickscreen.bonjour"))
        browser = nwBrowser
        isScanning = true
    }

    public func stopBonjourScan() {
        browser?.cancel()
        browser = nil
        isScanning = false
    }

    private func handleBonjourChanges(results: Set<NWBrowser.Result>, changes: Set<NWBrowser.Result.Change>) {
        for change in changes {
            switch change {
            case .added(let result), .changed(old: _, new: let result, flags: _):
                resolveBonjourResult(result)
            case .removed(let result):
                if let key = Self.bonjourServiceKey(for: result.endpoint) {
                    if serviceKeyToDeviceID[key] != nil {
                        removeBonjourService(serviceKey: key)
                    } else if case let .bonjour(record) = result.metadata,
                              let txtID = record.dictionary["id"], !txtID.isEmpty,
                              !favorites.isManualDevice(deviceID: txtID),
                              !unicastProbedDeviceIDs.contains(txtID) {
                        remove(deviceID: txtID)
                    }
                }
            case .identical:
                break
            @unknown default:
                break
            }
        }
        _ = results
    }

    private static func bonjourServiceKey(for endpoint: NWEndpoint) -> String? {
        guard case let .service(name, type, domain, interface) = endpoint else { return nil }
        let ifaceName = interface?.name ?? "any"
        return "\(name).\(type).\(domain)@\(ifaceName)"
    }

    private func resolveBonjourResult(_ result: NWBrowser.Result) {
        guard case let .service(name, _, _, _) = result.endpoint,
              let serviceKey = Self.bonjourServiceKey(for: result.endpoint) else { return }
        var txtDict: [String: String] = [:]
        if case let .bonjour(record) = result.metadata {
            for (key, value) in record.dictionary {
                txtDict[key] = value
            }
        }

        guard !["true", "1"].contains(txtDict["diagnostics_only"]?.lowercased() ?? "") else { return }
        let capturedTxt = txtDict

        // Resolve endpoint address asynchronously via NWConnection probe (no payload sent)
        let connection = NWConnection(to: result.endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let remoteEndpoint = connection.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remoteEndpoint {
                    let hostString: String
                    switch host {
                    case .ipv4(let addr):
                        hostString = addr.debugDescription
                    case .ipv6(let addr):
                        hostString = addr.debugDescription
                    case .name(let hostname, _):
                        hostString = hostname
                    @unknown default:
                        hostString = ""
                    }
                    let cleanHost = hostString.split(separator: "%").first.map(String.init) ?? hostString
                    if let device = try? DiscoveredDevice.fromBonjour(
                        instanceName: name,
                        host: cleanHost,
                        port: port.rawValue,
                        txtRecord: capturedTxt
                    ) {
                        Task { @MainActor [weak self] in
                            self?.upsertBonjourDevice(device, serviceKey: serviceKey)
                        }
                    }
                }
                connection.cancel()
            } else if case .failed = state {
                connection.cancel()
            }
        }
        connection.start(queue: DispatchQueue(label: "com.quickscreen.bonjour.resolve"))
    }

    private func rebuildSortedList() {
        let favs = favorites.starredDeviceIDs
        starredDeviceIDs = favs
        devices = deviceMap.values.sorted { lhs, rhs in
            let lhsFav = favs.contains(lhs.id)
            let rhsFav = favs.contains(rhs.id)
            if lhsFav != rhsFav {
                return lhsFav && !rhsFav
            }
            return lhs.roomName.localizedStandardCompare(rhs.roomName) == .orderedAscending
        }
        offlineFavorites = favorites.favoriteRecords.filter { deviceMap[$0.id] == nil && accepts($0.toDiscoveredDevice()) }
    }
}
