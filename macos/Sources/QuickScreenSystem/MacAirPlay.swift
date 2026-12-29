import Foundation
import Darwin
import CryptoKit

/// Client for the bundled AirPlay process or the standalone development helper.
@MainActor public final class MacAirPlay {
    private let executable: URL
    private let directoryDepth: Int
    private let expectedDigest: String?
    public var usesBundledHelper: Bool { expectedDigest != nil }

    private func trusted(_ info: stat) -> Bool {
        (info.st_uid == getuid() || (usesBundledHelper && info.st_uid == 0)) && info.st_mode & 0o022 == 0
    }

    public private(set) var isRunning = false
    public var isAvailable: Bool {
        let path = executable.path
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        // Never execute a symlink or a helper writable by another account.
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              trusted(info) else { return false }
        var directory = executable
        for _ in 0..<directoryDepth {
            directory.deleteLastPathComponent()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  trusted(info) else { return false }
        }
        guard let expectedDigest else { return true }
        guard expectedDigest.count == 64, let bytes = try? Data(contentsOf: executable, options: .mappedIfSafe)
        else { return false }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expectedDigest
    }

    public convenience init(helperURL: URL? = nil) {
        self.init(bundle: .main, userHelper: URL.applicationSupportDirectory
            .appendingPathComponent("QuickScreen/AirPlay/quickscreen-airplay"), override: helperURL)
    }

    init(bundle: Bundle, userHelper: URL, override: URL? = nil) {
        let packaged = bundle.bundleURL.appendingPathComponent("Contents/Helpers/quickscreen-airplay")
        let digest = bundle.infoDictionary?["QSAirPlayHelperSHA256"]
        if let override {
            executable = override
            expectedDigest = nil
            directoryDepth = 1
        } else if digest != nil || FileManager.default.fileExists(atPath: packaged.path) {
            // A damaged packaged installation must never fall back to an unrelated user copy.
            executable = packaged
            expectedDigest = digest as? String ?? ""
            directoryDepth = 2
        } else {
            executable = userHelper
            expectedDigest = nil
            directoryDepth = 4 // From ~/Library down.
        }
    }

    public private(set) var port: UInt16?
    private(set) var mirrorMode = AirPlayMirrorMode(width: 1920, height: 1080, fps: 60)

    func configureMirror(_ mode: AirPlayMirrorMode) {
        guard mode != mirrorMode else { return }
        if isRunning {
            do { try commands?.write(contentsOf: Data("D \(mode.wireValue)\n".utf8)) }
            catch { return }
        }
        mirrorMode = mode
    }
    var waitForDecoder: (() async -> Void)?
    public var onVideo: ((Data, Bool, UInt32) -> Void)?
    public var onHEVC: ((Data, Bool, UInt32) -> Void)?
    public var onPCM: ((Data, Int, Int) -> Void)?
    public var onURL: ((URL) -> Void)?
    public var onEnd: (() -> Void)?
    public var onRate: ((Float) -> Void)?
    public var onSeek: ((Double) -> Void)?
    public var onVolume: ((Float) -> Void)?

    private var process: Process?
    private var commands: FileHandle?
    private enum Media { case idle, audio, video }
    private var media: Media = .idle

    private static func identity() -> String {
        let key = "QuickScreen.airplayLocalAddress"
        if let id = UserDefaults.standard.string(forKey: key),
           id.range(of: #"^02(:[0-9A-F]{2}){5}$"#, options: .regularExpression) != nil {
            return id
        }
        let id = "02" + (0..<5).map { _ in String(format: ":%02X", UInt8.random(in: 0...255)) }.joined()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    public func start(name: String) throws {
        guard isAvailable else { throw CocoaError(.fileReadNoPermission) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 50, !name.contains(".local"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw CocoaError(.fileReadInvalidFileName) }
        stop()
        let task = Process()
        let input = Pipe(), output = Pipe()
        task.executableURL = executable
        task.arguments = [name, Self.identity()]
        var environment = ProcessInfo.processInfo.environment
        environment["QS_MIRROR_MODE"] = mirrorMode.wireValue
        task.environment = environment
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        process = task
        commands = input.fileHandleForWriting
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let stream = output.fileHandleForReading
        guard let (kind, data) = Self.next(stream, timeout: 2_000), kind == 82,
              let value = UInt16(String(decoding: data, as: UTF8.self)), value > 0 else {
            stop()
            throw CocoaError(.executableLoad)
        }
        port = value
        isRunning = true
        // A single worker supplies bounded back-pressure. Do not queue unlimited
        // frame data or retain a receiver that has been replaced by another.
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { try? stream.close() }
            while let (kind, bytes) = Self.next(stream) {
                guard await self?.consume(kind, bytes, task) == true else { return }
            }
            await self?.exited(task)
        }
    }

    private func exited(_ task: Process) {
        guard process === task else { return }
        stop()
        onEnd?()
    }

    private func consume(_ kind: UInt8, _ bytes: Data, _ task: Process) async -> Bool {
        guard process === task else { return false }
        switch kind {
        case 86, 72: // V / H
            await waitForDecoder?()
            guard process === task else { return false }
            guard bytes.count > 5 else { return true }
            let timestamp = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            media = .video
            let callback = kind == 86 ? onVideo : onHEVC
            callback?(Data(bytes.dropFirst(5)), bytes[4] != 0, timestamp)
        case 65: // A
            if !bytes.isEmpty, bytes.count % 4 == 0 {
                if media == .idle { media = .audio }
                onPCM?(bytes, 44100, 2)
            }
        case 66: // RAOP audio worker ended. A mirror can live without audio.
            if media == .audio {
                media = .idle
                onEnd?()
            }
        case 76:
            if let db = Float(String(decoding: bytes, as: UTF8.self)), (0...1).contains(db) { onVolume?(db) }
        case 85: // U
            guard bytes.count <= 8192, let value = String(data: bytes, encoding: .utf8),
                  let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil else { return true }
            media = .video
            onURL?(url)
        case 69:
            if media != .idle {
                media = .idle
                onEnd?()
            }
        case 84: if let value = Float(String(decoding: bytes, as: UTF8.self)), value.isFinite { onRate?(value) }
        case 83: if let value = Double(String(decoding: bytes, as: UTF8.self)), value.isFinite { onSeek?(value) }
        default: break
        }
        return true
    }

    /// The bundled protocol adapter exposes one local master playlist. Never
    /// grant a general loopback exception for URLs supplied by a sender.
    public func isLocalPlaylist(_ url: URL) -> Bool {
        guard isRunning, let port else { return false }
        return url.absoluteString == "http://localhost:\(port)/master.m3u8"
    }

    public func updatePlayback(position: Double, duration: Double, rate: Float,
                               ready: Bool = true, buffering: Bool = false) {
        guard isRunning, position.isFinite, duration.isFinite, rate.isFinite else { return }
        try? commands?.write(contentsOf: Data("P \(position) \(duration) \(rate) \(ready ? 1 : 0) \(buffering ? 1 : 0)\n".utf8))
    }

    public func stop() {
        let previous = process
        media = .idle
        process = nil
        try? commands?.close()
        commands = nil
        port = nil
        isRunning = false
        if let previous, previous.isRunning {
            previous.terminate()
            previous.waitUntilExit()
        }
    }

    isolated deinit { stop() }

    private nonisolated static func next(_ handle: FileHandle, timeout: Int32 = -1) -> (UInt8, Data)? {
        func read(_ length: Int) -> Data? {
            var bytes = Data()
            while bytes.count < length {
                var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&fd, 1, timeout) == 1, fd.revents & Int16(POLLIN) != 0,
                      let chunk = try? handle.read(upToCount: length - bytes.count), !chunk.isEmpty else { return nil }
                bytes.append(chunk)
            }
            return bytes
        }
        guard let head = read(5) else { return nil }
        let length = head.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard length <= 16 * 1024 * 1024, let body = read(length) else { return nil }
        return (head[0], body)
    }
}
