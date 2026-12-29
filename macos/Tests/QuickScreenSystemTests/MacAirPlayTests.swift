import AVFoundation
import XCTest
import CryptoKit
import QuickScreenKit
@testable import QuickScreenSystem

@MainActor
func installedAirPlayForTesting() throws -> MacAirPlay {
    guard let path = ProcessInfo.processInfo.environment["QS_TEST_APP_PATH"] else { return MacAirPlay() }
    let bundle = try XCTUnwrap(Bundle(url: URL(fileURLWithPath: path)))
    let adapter = MacAirPlay(bundle: bundle, userHelper: URL(fileURLWithPath: "/nonexistent"))
    XCTAssertTrue(adapter.usesBundledHelper)
    XCTAssertTrue(adapter.isAvailable)
    return adapter
}

final class MacAirPlayTests: XCTestCase {
    @MainActor
    func testMirroringReportsActualDecodedPixelsSeparatelyFromOffer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1")
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        guard let encoder = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("Needs ffmpeg") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false), air: try integrationReceiver())
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        var settings = s.service.settings
        settings.dlna = false
        settings.debug = true
        settings.name = "QuickScreen Local Test"
        settings.airPlayResolution = "5k"
        try s.service.save(settings)
        let screen = try XCTUnwrap(s.monitors.first)
        s.readMonitors = {
            [ReceiverMonitor(number: screen.number, name: "Studio", frame: screen.frame,
                target: DisplayTarget(id: "local", width: 5120, height: 2880, logicalWidth: 2560, logicalHeight: 1440, hz: 60))]
        }
        try s.service.start(host: "127.0.0.1", port: 0)
        s.refresh()
        for (w,h,hevc) in [(5120,2880,false),(5120,2880,true),(3840,2160,true),(1920,1080,false)] {
            let ff = Process(), out = Pipe()
            ff.executableURL = URL(fileURLWithPath: encoder)
            ff.standardOutput = out
            ff.arguments = ["-v","error","-f","lavfi","-i","color=navy:size=\(w)x\(h)","-frames:v","1","-an",
                            "-c:v",hevc ? "libx265" : "libx264","-preset","ultrafast"] +
                (hevc ? ["-x265-params","log-level=error:pools=2"] : []) + ["-f", hevc ? "hevc" : "h264","pipe:1"]
            try ff.run()
            var data = out.fileHandleForReading.readDataToEndOfFile()
            if w == 5120 && hevc {
                // HEVC filler_data NAL pushes the access unit past the Direct 4 MiB limit.
                data += Data([0,0,1,76,1])
                data += Data(repeating: 255, count: 4 * 1024 * 1024)
                data.append(128)
            }
            ff.waitUntilExit()
            XCTAssertEqual(ff.terminationStatus, 0)
            let callback = try XCTUnwrap(hevc ? s.air.onHEVC : s.air.onVideo)
            callback(data, true, 0)
            for _ in 0..<150 where s.frameCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(s.display.pictureSize, CGSize(width:w,height:h))
            XCTAssertTrue(s.display.debugText.contains("声明 5120×2880 @30"))
            XCTAssertTrue(s.display.debugText.contains("实收 \(w)×\(h)"))
            XCTAssertTrue(s.display.debugText.contains(hevc ? "H.265" : "H.264"))
            if w == 5120 {
                let hud = s.display.debugText
                for line in hud.components(separatedBy: "\n") where line.contains("硬件解码") || line.contains("解码延迟") {
                    print("5K \(hevc ? "HEVC" : "AVC") \(line)")
                }
                XCTAssertTrue(hud.contains("排队 ") && hud.contains("处理 ") && hud.contains("主线程 "))
                XCTAssertTrue(hud.contains("追赶 0") && hud.contains("解码失败 0") && hud.contains("显示拒帧 0"))
                XCTAssertTrue(hud.contains("当前硬解") || hud.contains("当前软解") || hud.contains("硬解请求失败"))
                if !hevc && (hud.contains("当前软解") || hud.contains("硬解请求失败")) {
                    XCTAssertTrue(hud.contains("建议 4K 或 Direct 5K"))
                    XCTAssertFalse(hud.contains("质量 优秀"))
                } else if hud.contains("当前硬解") {
                    XCTAssertFalse(hud.contains("建议 4K 或 Direct 5K"))
                }
            }
            if w == 3840 { XCTAssertTrue(s.display.debugText.contains("1.33×")) }
            if w == 1920 {
                settings.airPlayResolution = "1080p"
                try s.service.save(settings)
                XCTAssertTrue(s.display.debugText.contains("声明 5120×2880"))
                XCTAssertGreaterThan(s.frameCount, 0)
            }
            s.air.onEnd?()
            XCTAssertNil(s.display.pictureSize)
        }
        XCTAssertEqual(s.air.mirrorMode.width, 1920)
    }

    @MainActor
    func testReceiverOffersDisplayPixelsAndChangesModeWithoutRestarting() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1")
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false), air: try integrationReceiver())
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        var settings = s.service.settings
        settings.dlna = false
        settings.name = "QuickScreen Local Test"
        try s.service.save(settings)
        s.readMonitors = {
            [ReceiverMonitor(number: 23, name: "Studio", frame: .init(x: 0,y: 0,width: 2560,height: 1440),
                target: DisplayTarget(id: "local", width: 5120, height: 2880, logicalWidth: 2560, logicalHeight: 1440, hz: 60))]
        }
        try s.service.start(host: "127.0.0.1", port: 0)
        s.refresh()
        let port = try XCTUnwrap(s.air.port)
        func offer() throws -> [Int] {
            let fd = try connectAirPlayTestSocket(port: port)
            let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? socket.close() }
            try socket.write(contentsOf: Data("GET /info RTSP/1.0\r\nCSeq: 1\r\n\r\n".utf8))
            var data = Data()
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while data.count < 65536, poll(&p, 1, 1500) == 1 {
                let bytes = socket.availableData
                if bytes.isEmpty { break }
                data += bytes
                guard let split = data.range(of: Data("\r\n\r\n".utf8)),
                      let info = try? PropertyListSerialization.propertyList(from: data[split.upperBound...], format: nil) as? [String: Any],
                      let display = (info["displays"] as? [[String: Any]])?.first else { continue }
                return ["widthPixels","heightPixels","maxFPS"].compactMap { display[$0] as? Int }
            }
            throw URLError(.cannotParseResponse)
        }
        XCTAssertEqual(try offer(), [3840,2160,60])
        settings.airPlayResolution = "5k"
        settings.airPlayFPS = "60"
        try s.service.save(settings)
        for _ in 0..<30 {
            if try offer() == [5120,2880,60] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(s.air.port, port)
        XCTAssertEqual(try offer(), [5120,2880,60])
        XCTAssertEqual(MacReceiver(directory: root).settings.airPlayResolution, "5k")
        // Two undecodable HEVC keyframes before the first picture. Only the
        // next handshake may change, and the user's 5K preference must survive.
        let receive = try XCTUnwrap(s.air.onHEVC)
        for (previous, next) in [(5120,3840),(3840,1920)] {
            for t: UInt32 in [0,1000] {
                receive(Data([0,0,0,1,38,1,42]), true, t)
                try await Task.sleep(for: .milliseconds(80))
            }
            XCTAssertEqual(try offer().first, previous)
            s.air.onEnd?()
            for _ in 0..<25 {
                if try offer().first == next { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(try offer().first, next)
            XCTAssertEqual(s.service.settings.airPlayResolution, "5k")
        }
        settings.airPlayResolution = "4k"
        try s.service.save(settings)
        XCTAssertEqual(s.air.mirrorMode.width, 3840)
    }

    @MainActor
    func testAbsentOptionalHelperLeavesReceiverStopped() async throws {
        let adapter = MacAirPlay(helperURL: URL(fileURLWithPath: "/nonexistent/quickscreen-airplay"))
        XCTAssertFalse(adapter.isAvailable)
        XCTAssertThrowsError(try adapter.start(name: "QuickScreen Test"))
        XCTAssertFalse(adapter.isRunning)
        adapter.stop()
        adapter.stop()
    }

    @MainActor
    func testBundledHelperIsRequiredAndVerifiedEvenWithLegacyCopy() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("QuickScreen.app")
        let binary = app.appendingPathComponent("Contents/Helpers/quickscreen-airplay")
        let legacy = root.appendingPathComponent("Library/Application Support/QuickScreen/AirPlay/quickscreen-airplay")
        let data = Data("test fixture".utf8)
        for file in [binary, legacy] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertTrue(fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o755]))
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let plist = ["CFBundleIdentifier": "test.\(UUID().uuidString)", "QSAirPlayHelperSHA256": digest]
        try PropertyListEncoder().encode(plist).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        let receiver = MacAirPlay(bundle: bundle, userHelper: legacy)
        XCTAssertTrue(receiver.usesBundledHelper)
        XCTAssertTrue(receiver.isAvailable)
        try Data("modified".utf8).write(to: binary)
        XCTAssertFalse(receiver.isAvailable)
        XCTAssertThrowsError(try receiver.start(name: "QuickScreen Test"))
        try fm.removeItem(at: binary)
        XCTAssertFalse(MacAirPlay(bundle: bundle, userHelper: legacy).isAvailable)
        try fm.createSymbolicLink(at: binary, withDestinationURL: legacy)
        XCTAssertFalse(MacAirPlay(bundle: bundle, userHelper: legacy).isAvailable)
        XCTAssertTrue(MacAirPlay(bundle: .main, userHelper: legacy).isAvailable)
    }

    @MainActor
    private func integrationReceiver() throws -> MacAirPlay {
        let env = ProcessInfo.processInfo.environment
        if env["QS_TEST_APP_PATH"] != nil || env["QS_TEST_INSTALLED_AIRPLAY"] == "1" {
            return try installedAirPlayForTesting()
        }
        return MacAirPlay(helperURL: helper)
    }

    private var helper: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AirPlayHelper/build/quickscreen-airplay")
    }

    @MainActor
    func testReceiverStartupPublishesActualPortAndStopReleasesIt() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1" else {
            throw XCTSkip("Optional helper test. Build helper and set QS_TEST_AIRPLAY=1.")
        }
        let adapter = try integrationReceiver()
        defer { adapter.stop() }
        for _ in 0..<2 {
            try adapter.start(name: "QuickScreen Local Test")
            XCTAssertTrue(adapter.isRunning)
            let port = try XCTUnwrap(adapter.port)
            XCTAssertGreaterThan(port, 0)
            let local = try XCTUnwrap(URL(string: "http://localhost:\(port)/master.m3u8"))
            XCTAssertTrue(adapter.isLocalPlaylist(local))
            for address in ["http://localhost:1/master.m3u8", "http://127.0.0.1:\(port)/master.m3u8",
                            "http://localhost:\(port)/master.m3u8?foo=1","http://localhost:\(port)/other"] {
                XCTAssertFalse(adapter.isLocalPlaylist(try XCTUnwrap(URL(string: address))))
            }
            adapter.stop()
            XCTAssertFalse(adapter.isLocalPlaylist(local))
            XCTAssertFalse(adapter.isRunning)
            XCTAssertNil(adapter.port)
        }
    }

    @MainActor
    func testReportsBufferingAndReadyPlaybackStates() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1")
        let adapter = try integrationReceiver()
        defer { adapter.stop() }
        try adapter.start(name: "QuickScreen Local Test")
        let port = try XCTUnwrap(adapter.port)
        let session = UUID().uuidString
        try sendAirPlayPost("play", port: port, session: session, target: "https://example.invalid/demo.mp4")
        var req = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/playback-info")),
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        req.setValue(session, forHTTPHeaderField: "X-Apple-Session-ID")
        for (ready, buffering, rate) in [(false, true, Float(1)), (true, true, 1.5), (true, true, 0), (true, false, 1)] {
            adapter.updatePlayback(position: 3, duration: 30, rate: rate, ready: ready, buffering: buffering)
            try await Task.sleep(for: .milliseconds(30))
            let (data, _) = try await URLSession.shared.data(for: req)
            let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual((info["readyToPlay"] as? NSNumber)?.boolValue, ready)
            XCTAssertEqual((info["playbackBufferEmpty"] as? NSNumber)?.boolValue, buffering)
            XCTAssertEqual((info["playbackLikelyToKeepUp"] as? NSNumber)?.boolValue, ready && !buffering)
            XCTAssertEqual((info["rate"] as? NSNumber)?.doubleValue, Double(rate))
        }
    }

    @MainActor
    func testUnprotectedAirPlayURLPlaybackAndStop() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1" else {
            throw XCTSkip("Requires optional AirPlay helper")
        }
        let adapter = try integrationReceiver()
        defer { adapter.stop() }
        var events: [String] = []
        adapter.onURL = { events.append($0.absoluteString) }
        adapter.onEnd = { events.append("end") }
        try adapter.start(name: "QuickScreen Local Test")
        let port = try XCTUnwrap(adapter.port)
        let target = "https://example.invalid/movie.mp4"
        let session = UUID().uuidString
        try sendAirPlayPost("play", port: port, session: session, target: target)
        try sendAirPlayPost("stop", port: port, session: session)
        for _ in 0..<50 where events.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(events, [target, "end"])
    }

    @MainActor
    func testInstalledHelperHandsOffSilentHLSToSystemPlayer() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_INSTALLED_AIRPLAY"] == "1" else {
            throw XCTSkip("Requires installed AirPlay helper")
        }
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: player.player)
        defer { player.stop(); layer.player = nil }
        let adapter = try integrationReceiver()
        defer { adapter.stop() }
        adapter.onURL = { url in
            guard url == media.url else { return }
            player.play(url)
        }
        adapter.onSeek = { player.seek($0) }
        adapter.onEnd = { player.stop() }
        try adapter.start(name: "QuickScreen Local Test")
        let port = try XCTUnwrap(adapter.port)
        let session = UUID().uuidString
        try sendAirPlayPost("play", port: port, session: session, target: media.url.absoluteString, start: 5.0)
        for _ in 0..<80 where player.position < 0.2 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThanOrEqual(player.position, 4.9)
        XCTAssertEqual(player.duration, 12, accuracy: 0.15)
        XCTAssertTrue(player.isPlaying)
        try sendAirPlayPost("stop", port: port, session: session)
        for _ in 0..<20 where player.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(player.player.currentItem)
    }

    @MainActor
    func testMirrorCallbackPreservesAccessUnitTimingAndKeyframes() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1" else {
            throw XCTSkip("Requires optional AirPlay fixture")
        }
        let adapter = MacAirPlay(helperURL: helper.deletingLastPathComponent().appendingPathComponent("test-feed"))
        defer { adapter.stop() }
        var frames: [(Data, Bool, UInt32)] = []
        adapter.onVideo = { frames.append(($0,$1,$2)) }
        try adapter.start(name: "QuickScreen Local Test")
        for _ in 0..<50 where frames.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(frames.count, 2)
        let key = try XCTUnwrap(frames.first)
        XCTAssertTrue(key.1)
        XCTAssertEqual(key.0, Data([0,0,0,1,0x67,1,0,0,1,0x65,2]))
        XCTAssertEqual(frames.last?.1, false)
        XCTAssertEqual(frames.last?.2, 1033)
    }

    @MainActor
    func testRAOPRendersKnownLosslessStereoSamples() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1" else {
            throw XCTSkip("Requires optional AirPlay fixture")
        }
        let adapter = MacAirPlay(helperURL: helper.deletingLastPathComponent().appendingPathComponent("test-feed"))
        defer { adapter.stop() }
        var pcm = Data()
        adapter.onPCM = { data, rate, channels in
            XCTAssertEqual(rate, 44100)
            XCTAssertEqual(channels, 2)
            pcm.append(data)
        }
        try adapter.start(name: "QuickScreen Local Test")
        for _ in 0..<50 where pcm.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pcm.count, 352 * 4)
        XCTAssertEqual([UInt8](pcm.prefix(8)), [0x20,0xf9,0xb8,0x0b, 0x2a,0xf9,0xa9,0x0b])
    }

    @MainActor
    func testDeclinesHelperInAnotherUsersWritableDirectory() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let executable = parent.appendingPathComponent("quickscreen-airplay")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        XCTAssertTrue(MacAirPlay(helperURL: executable).isAvailable)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: parent.path)
        XCTAssertFalse(MacAirPlay(helperURL: executable).isAvailable)
    }

    @MainActor
    func testAudioEndOnlyEndsStandaloneAudioSession() async throws {
        guard ProcessInfo.processInfo.environment["QS_TEST_AIRPLAY"] == "1" else {
            throw XCTSkip("Requires optional AirPlay fixture")
        }
        let adapter = MacAirPlay(helperURL: helper.deletingLastPathComponent().appendingPathComponent("test-feed"))
        defer { adapter.stop() }
        var endCount = 0
        adapter.onEnd = { endCount += 1 }
        for name in ["QuickScreen Audio Test", "QuickScreen Mirror Test"] {
            var received = false
            adapter.onPCM = { _, _, _ in received = true }
            try adapter.start(name: name)
            for _ in 0..<50 where !received { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(received)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(endCount, 1)
            adapter.stop()
        }
    }
}

func connectAirPlayTestSocket(port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        close(fd)
        throw URLError(.cannotConnectToHost)
    }
    return fd
}

func sendAirPlayPost(_ action: String, port: UInt16, session: String, target: String = "", start: Double = 0) throws {
    let fd = try connectAirPlayTestSocket(port: port)
    defer { close(fd) }
    let body = action == "play" ? try PropertyListSerialization.data(
        fromPropertyList: ["uuid": UUID().uuidString, "Content-Location": target, "Start-Position-Seconds": start], format: .binary, options: 0) : Data()
    let head = "POST /\(action) HTTP/1.1\r\nHost: localhost\r\nX-Apple-Session-ID: \(session)\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\n\r\n"
    let data = Data(head.utf8) + body
    XCTAssertEqual(data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }, data.count)
    var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&poller, 1, 2000) == 1 else { return XCTFail("No response") }
    var reply = [UInt8](repeating: 0, count: 512)
    let length = read(fd, &reply, reply.count)
    XCTAssertTrue(String(decoding: reply.prefix(max(0, length)), as: UTF8.self).contains("200 OK"))
}
