import AVFoundation
import AppKit
import XCTest
@testable import QuickScreenSystem

@MainActor
final class AirPlaySessionTests: XCTestCase {
    private func checkEnvironment() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["QS_TEST_INSTALLED_AIRPLAY"] == "1" && env["QS_LAN_TEST"] == "1",
                          "Needs installed optional receiver and explicit LAN test opt-in")
    }

    func testInstalledHelperPlaysLocalNetworkHLSAndStops() async throws {
        try checkEnvironment()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        var config = s.service.settings
        config.debug = true
        try s.service.save(config)
        try s.start()
        defer { s.stop() }
        let host = try XCTUnwrap(s.service.endpoint?.host)
        let port = try XCTUnwrap(s.air.port)
        let clip = try LocalMedia()
        defer { clip.finish() }
        // Expose only these synthetic bytes, never files requested by a remote client.
        var files: [String: ReceiverHTTP.Response] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: clip.directory, includingPropertiesForKeys: nil) {
            guard ["ts", "m3u8"].contains(url.pathExtension) else { continue }
            let mime = url.pathExtension == "ts" ? "video/mp2t" : "application/vnd.apple.mpegurl"
            files["HEAD /\(url.lastPathComponent)"] = .init(200, mime: mime)
            files["GET /\(url.lastPathComponent)"] = .init(200, try Data(contentsOf: url), mime: mime)
        }
        let http = try ReceiverHTTP(host: host, port: 0) { [files] req in
            files[req.line.split(separator: " ").prefix(2).joined(separator: " ")] ?? .init(404)
        }
        defer { http.stop() }
        let source = "http://\(host):\(http.port)/media.m3u8"
        let session = UUID().uuidString
        let layer = AVPlayerLayer(player: s.player.player)
        defer { layer.player = nil }
        try sendAirPlayPost("play", port: port, session: session, target: source)
        for _ in 0..<80 where s.player.position < 0.2 || !layer.isReadyForDisplay {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(s.source, "AirPlay")
        XCTAssertTrue(s.player.isActive)
        XCTAssertGreaterThan(s.player.position, 0.1)
        XCTAssertTrue(layer.isReadyForDisplay)
        XCTAssertEqual(s.player.duration, 12, accuracy: 0.15)
        // The sender must also see AVPlayer's position and duration.
        let infoURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/playback-info"))
        var req = URLRequest(url: infoURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        req.setValue(session, forHTTPHeaderField: "X-Apple-Session-ID")
        var position = 0.0, duration = 0.0
        for _ in 0..<12 where position < 0.1 || duration < 1 {
            try await Task.sleep(for: .milliseconds(250))
            let (body, _) = try await URLSession.shared.data(for: req)
            let value = try PropertyListSerialization.propertyList(from: body, format: nil)
            let info = try XCTUnwrap(value as? [String: Any])
            position = (info["position"] as? NSNumber)?.doubleValue ?? 0
            duration = (info["duration"] as? NSNumber)?.doubleValue ?? 0
        }
        XCTAssertGreaterThan(position, 0.1)
        XCTAssertEqual(duration, 12, accuracy: 0.15)
        let height = Int(s.player.player.currentItem?.presentationSize.height ?? 0)
        XCTAssertGreaterThan(height, 0)
        XCTAssertTrue(s.display.debugText.contains("×" + String(height)), s.display.debugText)
        XCTAssertTrue(s.display.debugText.contains("AirPlay 视频直投"))
        XCTAssertTrue(s.display.debugText.contains("码率带宽:"))
        XCTAssertTrue(s.display.debugText.contains("传输统计:"))
        XCTAssertFalse(s.display.debugText.contains("http://"))
        let window = try XCTUnwrap(s.display.window)
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? ReceiverHUD }.first)
        XCTAssertFalse(overlay.isHidden)
        XCTAssertTrue(view.bounds.contains(overlay.frame))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
            timestamp:0, windowNumber:window.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
        let menu = try XCTUnwrap(view.menu(for:click))
        XCTAssertNil(menu.item(withTitle:"播放控制"))
        XCTAssertTrue(s.controls.isActive)
        XCTAssertTrue(s.controls.isPlaying)
        XCTAssertEqual(s.controls.duration, 12, accuracy: 0.15)
        for muted in [true, false] {
            let item = try XCTUnwrap(view.menu(for: click)?.item(withTitle: "静音"))
            XCTAssertEqual(item.state, muted ? .off : .on)
            menu.performActionForItem(at: menu.index(of: item))
            XCTAssertEqual(s.player.player.isMuted, muted)
            XCTAssertEqual(s.controls.muted, muted)
            let debug = try XCTUnwrap(view.menu(for: click)?.item(withTitle: "显示调试信息"))
            XCTAssertEqual(debug.state, muted ? .on : .off)
            menu.performActionForItem(at: menu.index(of: debug))
            XCTAssertEqual(overlay.isHidden, muted)
            XCTAssertEqual(s.controls.muted, muted)
            XCTAssertTrue(window.contentView === view)
        }
        let speeds = try XCTUnwrap(menu.item(withTitle:"播放速度")?.submenu)
        let choice = try XCTUnwrap(speeds.item(withTitle:"1.25×"))
        speeds.performActionForItem(at:speeds.index(of:choice))
        XCTAssertEqual(s.player.rate,1.25)
        XCTAssertTrue(s.display.debugText.contains("1.25×"))
        config.debug = false
        try s.service.save(config)
        XCTAssertTrue(overlay.isHidden)
        XCTAssertTrue(s.display.window === window && window.contentView === view)
        config.debug = true
        try s.service.save(config)
        XCTAssertFalse(overlay.isHidden)
        try sendAirPlayPost("rate?value=0", port: port, session: session)
        for _ in 0..<30 where s.player.isPlaying { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(s.player.isPlaying)
        try sendAirPlayPost("scrub?position=5", port: port, session: session)
        for _ in 0..<40 where abs(s.player.position - 5) > 0.25 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(s.player.position, 5, accuracy: 0.25)
        try sendAirPlayPost("rate?value=1.5", port: port, session: session)
        for _ in 0..<40 where s.player.position < 5.4 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(s.player.rate, 1.5)
        XCTAssertGreaterThan(s.player.position, 5.3)
        try sendAirPlayPost("stop", port: port, session: session)
        for _ in 0..<20 where !s.source.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(s.source.isEmpty)
        XCTAssertFalse(s.player.isActive)
        XCTAssertNil(s.display.window)
        // Reconnect with an actual poster. Neither a remote stop nor a lost
        // controller should expose the guide between video and the poster.
        let poster = directory.appendingPathComponent("standby.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:64,pixelsHigh:36,
            bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,
            bytesPerRow:0,bitsPerPixel:0))
        memset(bitmap.bitmapData!, 92, bitmap.bytesPerRow * bitmap.pixelsHigh)
        try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:poster)
        s.wallpaper = poster
        config.showStandby = true
        config.preferredDisplayMode = .window
        try s.service.save(config)
        for _ in 0..<50 where s.display.currentWallpaper == nil { try await Task.sleep(for:.milliseconds(20)) }
        let standbyWindow = try XCTUnwrap(s.display.window)
        func checkStandby() throws {
            XCTAssertTrue(s.source.isEmpty && !s.player.isActive)
            XCTAssertTrue(s.display.window === standbyWindow)
            XCTAssertFalse(s.display.pictureInPicture)
            XCTAssertTrue(s.display.debugText.contains("等待投屏"))
            XCTAssertFalse(s.display.debugText.contains("AirPlay 视频直投"))
            XCTAssertEqual(s.display.currentWallpaper,poster)
            let root = try XCTUnwrap(standbyWindow.contentView?.layer)
            XCTAssertEqual(root.sublayers?.first { $0.name == "CastGuideCard" }?.isHidden,true)
            XCTAssertNotNil(root.sublayers?.first { $0.name == "WallpaperSurface" }?.sublayers?.last?.contents)
        }
        try checkStandby()
        try sendAirPlayPost("play", port:port, session:session, target:source)
        for _ in 0..<80 where s.player.position < 0.15 { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertGreaterThan(s.player.position,0.1)
        s.display.pictureInPicture = true
        try sendAirPlayPost("stop", port:port, session:session)
        for _ in 0..<40 where s.player.isActive { try await Task.sleep(for:.milliseconds(25)) }
        try checkStandby()
        // The app on the phone can exit without ever issuing /stop.
        do {
            let controller = try connectAirPlayTestSocket(port: port)
            defer { close(controller) }
            let upgrade = "POST /reverse HTTP/1.1\r\nHost: localhost:\(port)\r\nX-Apple-Session-ID: \(session)\r\n"
                + "X-Apple-Purpose: event\r\nConnection: Upgrade\r\nUpgrade: PTTH/1.0\r\nContent-Length: 0\r\n\r\n"
            let payload = Data(upgrade.utf8)
            XCTAssertEqual(payload.withUnsafeBytes { write(controller, $0.baseAddress, $0.count) }, payload.count)
            var poller = pollfd(fd: controller, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 2000) == 1 else { return XCTFail("Missing /reverse response") }
            var reply = [UInt8](repeating: 0, count: 512)
            let n = read(controller, &reply, reply.count)
            XCTAssertTrue(String(decoding: reply.prefix(max(0, n)), as: UTF8.self).contains("101 Switching"))
            try sendAirPlayPost("play", port: port, session: session, target: source)
            for _ in 0..<80 where s.player.position < 0.15 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThan(s.player.position, 0.1)
        }
        for _ in 0..<60 where s.player.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(s.player.isActive)
        XCTAssertTrue(s.source.isEmpty)
        try checkStandby()
        // Lock during active playback without receiving /stop first.
        s.air.onURL?(try XCTUnwrap(URL(string: source)))
        for _ in 0..<60 where !s.player.isActive { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(s.player.isActive)
        s.pauseForLock()
        XCTAssertFalse(s.player.isActive)
        XCTAssertNil(s.display.window)
        XCTAssertNil(s.air.port)
    }

    func testSyntheticMirrorCallbacksDisplayVideoAndClear() async throws {
        try checkEnvironment()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        try s.start()
        defer { s.stop() }
        let data = try QualityBridge.sample()
        var config = s.service.settings
        config.debug = true
        try s.service.save(config)
        let callback = try XCTUnwrap(s.air.onVideo)
        var pos = 0
        for i in 0..<6 {
            let size = data[pos..<(pos + 4)].reduce(0) { $0 * 256 + Int($1) }
            pos += 4
            callback(data.subdata(in: pos..<(pos+size)), i == 0, UInt32(33*i))
            pos += size
            try await Task.sleep(for: .milliseconds(33))
        }
        for _ in 0..<60 where s.frameCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(s.source, "AirPlay")
        XCTAssertGreaterThan(s.frameCount, 0)
        XCTAssertNotNil(s.display.window)
        XCTAssertTrue(s.display.debugText.contains("AirPlay 屏幕镜像"))
        XCTAssertTrue(s.display.debugText.contains("解码延迟"))
        XCTAssertTrue(s.display.debugText.contains("关键帧 1"))
        s.air.onEnd?()
        XCTAssertTrue(s.display.debugText.isEmpty)
        XCTAssertTrue(s.source.isEmpty)
        XCTAssertNil(s.display.window)
        s.stop()
        XCTAssertNil(s.air.port)
    }

    // Unlike Direct, AirPlay cannot be asked for a replacement IDR after a
    // brief stall. A burst during first-window creation must not lose a P frame.
    func testBurstWithoutAnotherKeyframeDecodesUntilEnd() async throws {
        let s = MacReceivingSession(directory: FileManager.default.temporaryDirectory, display: ReceiverWindow(present: false))
        defer { s.stop() }
        let sample = try QualityBridge.sample()
        var count = 0
        s.playback.onFrame = { _ in count += 1 }
        var pos = 0
        for i in 0..<60 {
            let size = sample[pos..<(pos + 4)].reduce(0) { $0 * 256 + Int($1) }
            pos += 4
            await s.air.waitForDecoder?()
            s.playback.video(sample.subdata(in: pos..<(pos + size)), codec: .h264, key: i == 0, config: false, ptsMs: UInt32(33*i))
            pos += size
        }
        for _ in 0..<100 where count < 60 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(count, 60)
    }
}
