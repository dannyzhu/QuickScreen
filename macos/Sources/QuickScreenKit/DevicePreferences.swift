import Foundation

/// Only values describing requested presentation. No capture IDs, permissions, PINs or addresses.
public struct CastPreferences: Codable, Equatable, Sendable {
    public enum Field: String, Codable, CaseIterable, Sendable {
        case mode, extended, mirror, window, quality, aspect, audio, fixedFPS, automatic
    }

    public var mode: CastMode = .extend
    public var extended: VirtualDisplayPreset = .hd1080p60
    public var mirror: MirrorResolutionPreset = .hd1080p
    public var window: MirrorResolutionPreset = .hd1080p
    public var quality: StreamQualityTier = .high
    public var aspect: MirrorAspectMode = .keepNative
    public var audio = false
    public var dualAudio = false
    // Optional on disk so profiles saved before audio quality remain readable.
    private var audioQualityHz: UInt32?
    public var audioQuality: DirectAudioQuality {
        get { audioQualityHz.flatMap(DirectAudioQuality.init(rawValue:)) ?? .khz24 }
        set { audioQualityHz = newValue == .khz24 ? nil : newValue.rawValue }
    }
    public var fixedFPS = 0
    public var automatic = false

    public init() {}

    @MainActor public init(controller: CastController, fixedFPS: Int, automatic: Bool) {
        mode = controller.selectedMode
        extended = controller.selectedPreset
        mirror = controller.mirrorResolutionPreset
        window = controller.windowResolutionPreset
        quality = controller.qualityTier
        aspect = controller.mirrorAspectMode
        audio = controller.audioToTVEnabled
        dualAudio = controller.dualAudioEnabled
        audioQuality = controller.audioQuality
        self.fixedFPS = fixedFPS
        self.automatic = automatic
    }

    @MainActor public func apply(to controller: CastController) {
        controller.selectedMode = mode
        controller.selectedPreset = extended
        controller.mirrorResolutionPreset = mirror
        controller.windowResolutionPreset = window
        controller.qualityTier = quality
        controller.mirrorAspectMode = aspect
        controller.audioToTVEnabled = audio
        controller.dualAudioEnabled = dualAudio
        controller.audioQuality = audioQuality
    }

    public func overriding(_ fields: Set<Field>, with values: Self) -> Self {
        var result = self
        for field in fields {
            switch field {
            case .mode: result.mode = values.mode
            case .extended: result.extended = values.extended
            case .mirror: result.mirror = values.mirror
            case .window: result.window = values.window
            case .quality: result.quality = values.quality
            case .aspect: result.aspect = values.aspect
            case .audio:
                result.audio = values.audio
                result.dualAudio = values.dualAudio
                result.audioQuality = values.audioQuality
            case .fixedFPS: result.fixedFPS = values.fixedFPS
            case .automatic: result.automatic = values.automatic
            }
        }
        return result
    }

    public func clamped(to device: DiscoveredDevice) -> Self {
        var result = self
        result.extended = extended.clamped(to: device)
        result.mirror = mirror.clamped(to: device)
        result.window = window.clamped(to: device)
        return result
    }

    public func suggested(height: Int?, fps: Int?, for device: DiscoveredDevice) -> Self {
        var result = self
        if let height {
            let high = height >= 2160
            switch mode {
            case .extend:
                if !high { result.extended = .hd1080p60 }
                else if extended == .hd1080p60 { result.extended = .uhd4KHiDPI }
            case .mirror: result.mirror = high ? .uhd4K : .hd1080p
            case .appWindow: result.window = high ? .uhd4K : .hd1080p
            }
        }
        if let fps, [15, 20, 24, 30].contains(fps) { result.fixedFPS = fps }
        return result.clamped(to: device)
    }
}

public struct DevicePreferenceIdentity: Equatable, Sendable {
    let id: String
    let fingerprint: String

    public init?(_ device: DiscoveredDevice, verifiedFingerprint: String?) {
        let id = device.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.hasPrefix("manual-"), !id.hasPrefix("bonjour-"), id != device.host,
              let fp = verifiedFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fp.isEmpty else { return nil }
        self.id = id
        self.fingerprint = fp.lowercased()
    }
}

public struct DevicePreferenceRecord: Codable, Sendable, Equatable {
    fileprivate let fingerprint: String
    public fileprivate(set) var enabled: Bool
    public let fields: Set<CastPreferences.Field>
    public let values: CastPreferences

    public func resolved(over defaults: CastPreferences) -> CastPreferences {
        enabled ? defaults.overriding(fields, with: values) : defaults
    }
}

public struct DesktopPreference: Codable, Equatable, Sendable {
    public var shortEdge: Int
    public var scale: Int
    public var quality: StreamQualityTier
    public init(shortEdge: Int = 0, scale: Int = 0, quality: StreamQualityTier = .high) {
        self.shortEdge = shortEdge
        self.scale = scale
        self.quality = quality
    }
}

/// A failed write leaves both in-memory state and the last successfully saved file intact.
@MainActor
public final class DevicePreferences {
    private struct Screens: Codable {
        let fingerprint: String
        var values: [String: DesktopPreference]
    }

    private struct File: Codable {
        var screens: [String: Screens]?
        var devices: [String: DevicePreferenceRecord] = [:]
        var defaults: CastPreferences?
    }

    private let url: URL
    private var file = File()
    public private(set) var recovered = false
    public var defaults: CastPreferences? { file.defaults }

    public init(url: URL = URL.applicationSupportDirectory.appending(path: "QuickScreen/device-preferences.json")) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        } catch {
            recovered = true
            if let data = try? Data(contentsOf: url.appendingPathExtension("bak")),
               let valid = try? JSONDecoder().decode(File.self, from: data) { file = valid }
        }
    }

    public func hasEnabledPreference(for id: String) -> Bool {
        file.devices[id]?.enabled == true
    }

    public func record(for identity: DevicePreferenceIdentity) -> DevicePreferenceRecord? {
        guard let entry = file.devices[identity.id], entry.fingerprint == identity.fingerprint else { return nil }
        return entry
    }

    public func save(_ preferences: CastPreferences, fields: Set<CastPreferences.Field>, for identity: DevicePreferenceIdentity) throws {
        var next = file
        next.devices[identity.id] = DevicePreferenceRecord(
            fingerprint: identity.fingerprint, enabled: true, fields: fields, values: preferences
        )
        try commit(next)
    }

    public func saveDefaults(_ preferences: CastPreferences) throws {
        var next = file
        next.defaults = preferences
        try commit(next)
    }

    public func setEnabled(_ enabled: Bool, for identity: DevicePreferenceIdentity) throws {
        guard record(for: identity) != nil else { return }
        var next = file
        next.devices[identity.id]?.enabled = enabled
        try commit(next)
    }

    public func screen(for identity: DevicePreferenceIdentity, displayID: String) -> DesktopPreference? {
        guard let group = file.screens?[identity.id], group.fingerprint == identity.fingerprint,
              let entry = group.values[displayID], [0,1080,1440,2160].contains(entry.shortEdge),
              [0,100,150,200].contains(entry.scale) else { return nil }
        return entry
    }

    public func saveScreen(_ preference: DesktopPreference, for identity: DevicePreferenceIdentity, displayID: String) throws {
        guard !displayID.isEmpty, displayID.utf8.count <= 96 else { return }
        var next = file
        var groups = next.screens ?? [:]
        var group = groups[identity.id] ?? Screens(fingerprint: identity.fingerprint, values: [:])
        if group.fingerprint != identity.fingerprint {
            group = Screens(fingerprint: identity.fingerprint, values: [:])
        }
        group.values[displayID] = preference
        groups[identity.id] = group
        next.screens = groups
        try commit(next)
    }

    public func clear(_ identity: DevicePreferenceIdentity) throws {
        var next = file
        if record(for: identity) != nil { next.devices.removeValue(forKey: identity.id) }
        if next.screens?[identity.id]?.fingerprint == identity.fingerprint {
            next.screens?.removeValue(forKey: identity.id)
        }
        try commit(next)
    }

    private func commit(_ next: File) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode(next)
        try encoded.write(to: url, options: .atomic)
        file = next
        recovered = false
        // Refresh the backup on delete as well so recovery cannot bring back cleared preferences.
        let backup = url.appendingPathExtension("bak")
        do { try encoded.write(to: backup, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: backup) }
    }
}
