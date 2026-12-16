import Foundation

public enum CertTrustVerificationResult: Sendable, Equatable {
    case firstTrust
    case trusted
    case mismatch(expected: String, actual: String)
}

/// Trust-On-First-Use (TOFU) TLS certificate SHA-256 fingerprint store unified across
/// Bonjour device IDs, Quick-Connect manual IDs (`manual-<host>-<port>`), and raw hosts/IPs.
public final class TrustedDeviceCertStore: @unchecked Sendable {
    private struct PersistedStore: Codable {
        var byDeviceID: [String: String]
        var byHost: [String: String]
        var hostToDeviceID: [String: String]
    }

    private let lock = NSLock()
    private let storageURL: URL
    private var byDeviceID: [String: String]
    private var byHost: [String: String]
    private var hostToDeviceID: [String: String]

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageURL = appSupport
                .appendingPathComponent("QuickScreen", isDirectory: true)
                .appendingPathComponent("trusted_certs.json")
        }
        let loaded = Self.load(from: self.storageURL)
        self.byDeviceID = loaded.byDeviceID
        self.byHost = loaded.byHost
        self.hostToDeviceID = loaded.hostToDeviceID
    }

    public func expectedFingerprint(forDeviceID deviceID: String, host: String? = nil) -> String? {
        let canonicalID = Self.canonicalDeviceID(from: deviceID)
        let resolvedHost = Self.resolveHost(deviceID: deviceID, host: host)

        return lock.withLock {
            if let canonicalID, let fp = byDeviceID[canonicalID] {
                return fp
            }
            if let resolvedHost {
                if let linkedID = hostToDeviceID[resolvedHost], let fp = byDeviceID[linkedID] {
                    return fp
                }
                if let fp = byHost[resolvedHost] {
                    return fp
                }
            }
            return byDeviceID[deviceID]
        }
    }

    public func expectedFingerprint(for device: DiscoveredDevice) -> String? {
        expectedFingerprint(forDeviceID: device.id, host: device.host)
    }

    @discardableResult
    public func verifyOrTrust(
        deviceID: String,
        host: String? = nil,
        fingerprint: String
    ) -> CertTrustVerificationResult {
        let normalized = Self.normalize(fingerprint)
        let canonicalID = Self.canonicalDeviceID(from: deviceID)
        let resolvedHost = Self.resolveHost(deviceID: deviceID, host: host)
        guard (!deviceID.isEmpty || resolvedHost != nil), !normalized.isEmpty else {
            return .firstTrust
        }

        let (result, snapshot, url): (CertTrustVerificationResult, PersistedStore?, URL) = lock.withLock {
            // Check BOTH canonical deviceID and host records so a cert change at EITHER is caught!
            let idExpected: String? = canonicalID.flatMap { byDeviceID[$0] }
            let hostLinkedID: String? = resolvedHost.flatMap { hostToDeviceID[$0] }
            let hostExpected: String? = resolvedHost.flatMap { h in
                if let linked = hostLinkedID, let fp = byDeviceID[linked] {
                    return fp
                }
                return byHost[h]
            }

            if let existingByID = idExpected {
                if existingByID != normalized {
                    return (.mismatch(expected: existingByID, actual: normalized), nil, storageURL)
                }
            }
            if let existingByHost = hostExpected {
                if existingByHost != normalized {
                    return (.mismatch(expected: existingByHost, actual: normalized), nil, storageURL)
                }
            }

            if idExpected != nil || hostExpected != nil {
                var didMutate = false
                if let canonicalID, byDeviceID[canonicalID] != normalized {
                    byDeviceID[canonicalID] = normalized
                    didMutate = true
                }
                if let resolvedHost {
                    if byHost[resolvedHost] != normalized {
                        byHost[resolvedHost] = normalized
                        didMutate = true
                    }
                    if let canonicalID, hostToDeviceID[resolvedHost] != canonicalID {
                        hostToDeviceID[resolvedHost] = canonicalID
                        didMutate = true
                    }
                }
                let snap = didMutate ? PersistedStore(byDeviceID: byDeviceID, byHost: byHost, hostToDeviceID: hostToDeviceID) : nil
                return (.trusted, snap, storageURL)
            }

            // First trust for this device/host
            if let canonicalID {
                byDeviceID[canonicalID] = normalized
            } else if resolvedHost == nil, !deviceID.isEmpty {
                byDeviceID[deviceID] = normalized
            }
            if let resolvedHost {
                byHost[resolvedHost] = normalized
                if let canonicalID {
                    hostToDeviceID[resolvedHost] = canonicalID
                }
            }
            let snap = PersistedStore(byDeviceID: byDeviceID, byHost: byHost, hostToDeviceID: hostToDeviceID)
            return (.firstTrust, snap, storageURL)
        }

        if let snapshot {
            Self.save(snapshot, to: url)
        }
        return result
    }

    @discardableResult
    public func verifyOrTrust(device: DiscoveredDevice, fingerprint: String) -> CertTrustVerificationResult {
        verifyOrTrust(deviceID: device.id, host: device.host, fingerprint: fingerprint)
    }

    public func trust(fingerprint: String, forDeviceID deviceID: String, host: String? = nil) {
        let normalized = Self.normalize(fingerprint)
        let canonicalID = Self.canonicalDeviceID(from: deviceID)
        let resolvedHost = Self.resolveHost(deviceID: deviceID, host: host)
        guard (!deviceID.isEmpty || resolvedHost != nil), !normalized.isEmpty else { return }

        let (snapshot, url) = lock.withLock { () -> (PersistedStore, URL) in
            if let canonicalID {
                byDeviceID[canonicalID] = normalized
                // Update any hosts previously linked to this exact canonical deviceID
                for (knownHost, linkedID) in hostToDeviceID where linkedID == canonicalID {
                    byHost[knownHost] = normalized
                }
                if let resolvedHost {
                    byHost[resolvedHost] = normalized
                    hostToDeviceID[resolvedHost] = canonicalID
                }
            } else if let resolvedHost {
                byHost[resolvedHost] = normalized
                // If this host was linked to a canonical Bonjour deviceID, update that canonical record too
                if let linkedID = hostToDeviceID[resolvedHost] {
                    byDeviceID[linkedID] = normalized
                }
            } else if !deviceID.isEmpty {
                byDeviceID[deviceID] = normalized
            }
            return (PersistedStore(byDeviceID: byDeviceID, byHost: byHost, hostToDeviceID: hostToDeviceID), storageURL)
        }
        Self.save(snapshot, to: url)
    }

    public func trust(fingerprint: String, for device: DiscoveredDevice) {
        trust(fingerprint: fingerprint, forDeviceID: device.id, host: device.host)
    }

    public func clearTrust(forDeviceID deviceID: String, host: String? = nil) {
        let canonicalID = Self.canonicalDeviceID(from: deviceID)
        let resolvedHost = Self.resolveHost(deviceID: deviceID, host: host)

        let (snapshot, url) = lock.withLock { () -> (PersistedStore, URL) in
            if let canonicalID {
                byDeviceID.removeValue(forKey: canonicalID)
                let linkedHosts = hostToDeviceID.filter { $0.value == canonicalID }.map(\.key)
                for h in linkedHosts {
                    hostToDeviceID.removeValue(forKey: h)
                    byHost.removeValue(forKey: h)
                }
            } else if !deviceID.isEmpty {
                byDeviceID.removeValue(forKey: deviceID)
            }

            if let resolvedHost {
                if let linkedID = hostToDeviceID.removeValue(forKey: resolvedHost), canonicalID == nil {
                    byDeviceID.removeValue(forKey: linkedID)
                }
                byHost.removeValue(forKey: resolvedHost)
            }
            return (PersistedStore(byDeviceID: byDeviceID, byHost: byHost, hostToDeviceID: hostToDeviceID), storageURL)
        }
        Self.save(snapshot, to: url)
    }

    public func clearTrust(for device: DiscoveredDevice) {
        clearTrust(forDeviceID: device.id, host: device.host)
    }

    /// Formats a raw SHA-256 hex string into readable uppercase 4-character blocks
    /// (two lines of 8 blocks for 64-char SHA-256) for side-by-side verification with TV.
    public static func formatFingerprint(_ raw: String) -> String {
        let clean = normalize(raw).uppercased()
        guard !clean.isEmpty else { return "（无指纹）" }
        var blocks: [String] = []
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 4, limitedBy: clean.endIndex) ?? clean.endIndex
            blocks.append(String(clean[idx..<next]))
            idx = next
        }
        if blocks.count > 8 {
            let line1 = blocks.prefix(8).joined(separator: " ")
            let line2 = blocks.dropFirst(8).joined(separator: " ")
            return "\(line1)\n\(line2)"
        }
        return blocks.joined(separator: " ")
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    private static func normalizeHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        // Strip optional ":port" suffix for IPv4/hostname
        if let colon = trimmed.lastIndex(of: ":"),
           trimmed[trimmed.index(after: colon)...].allSatisfy(\.isNumber),
           !trimmed.contains("]") {
            let hostPart = String(trimmed[..<colon])
            return hostPart.isEmpty ? nil : hostPart
        }
        return trimmed
    }

    /// Returns `nil` when `deviceID` is a host-derived alias (`manual-<host>-<port>`,
    /// `bonjour-<host>:<port>`, or a raw IPv4 address), or the canonical Bonjour device ID otherwise.
    private static func canonicalDeviceID(from deviceID: String) -> String? {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if extractHostFromAliasID(trimmed) != nil {
            return nil
        }
        return trimmed
    }

    private static func resolveHost(deviceID: String, host: String?) -> String? {
        if let explicit = normalizeHost(host) {
            return explicit
        }
        return extractHostFromAliasID(deviceID)
    }

    private static func extractHostFromAliasID(_ deviceID: String) -> String? {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // "manual-192.168.1.88-9870"
        if trimmed.hasPrefix("manual-") {
            let remainder = String(trimmed.dropFirst("manual-".count))
            if let lastDash = remainder.lastIndex(of: "-"),
               remainder[remainder.index(after: lastDash)...].allSatisfy(\.isNumber) {
                let hostPart = String(remainder[..<lastDash])
                return hostPart.isEmpty ? nil : hostPart
            }
            return remainder.isEmpty ? nil : remainder
        }

        // "bonjour-192.168.1.88:9870"
        if trimmed.hasPrefix("bonjour-") {
            let remainder = String(trimmed.dropFirst("bonjour-".count))
            return normalizeHost(remainder)
        }

        // Raw IPv4 or IPv4:port (e.g. "192.168.1.88" or "192.168.1.88:9870")
        if let candidate = normalizeHost(trimmed), isIPv4Address(candidate) {
            return candidate
        }

        return nil
    }

    private static func isIPv4Address(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, let octet = Int(part), (0...255).contains(octet) else {
                return false
            }
        }
        return true
    }

    private static func load(from url: URL) -> PersistedStore {
        guard let data = try? Data(contentsOf: url) else {
            return PersistedStore(byDeviceID: [:], byHost: [:], hostToDeviceID: [:])
        }
        if let modern = try? JSONDecoder().decode(PersistedStore.self, from: data) {
            return modern
        }
        if let legacy = try? JSONDecoder().decode([String: String].self, from: data) {
            var ids: [String: String] = [:]
            var hosts: [String: String] = [:]
            for (k, v) in legacy {
                let norm = normalize(v)
                if let host = extractHostFromAliasID(k) {
                    hosts[host] = norm
                } else {
                    ids[k] = norm
                }
            }
            return PersistedStore(byDeviceID: ids, byHost: hosts, hostToDeviceID: [:])
        }
        return PersistedStore(byDeviceID: [:], byHost: [:], hostToDeviceID: [:])
    }

    private static func save(_ store: PersistedStore, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(store) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
