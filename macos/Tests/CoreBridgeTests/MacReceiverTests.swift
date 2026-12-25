import Foundation
import CoreImage
import CoreBridge
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

@MainActor final class MacReceiverTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func testRestartKeepsPeerTrustAndReleasesPort() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try RustCoreLoopbackReceiver(identityDirectory: root)
        let trusted = try XCTUnwrap(first.certSha256)
        first.stop()
        let second = try RustCoreLoopbackReceiver(tcpPort: first.tcpPort, identityDirectory: root)
        defer { second.stop() }
        XCTAssertEqual(second.certSha256, trusted)
    }

    func testDirectAudioKeepsUpWithSmallCoreAudioBuffersBetweenVideoFrames() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // A 128-frame device at 48 kHz delivers 375 packets per second even
        // when the desktop stops changing and the video encoder is idle.
        let chunks = (0..<376).map { i in
            (0..<128).flatMap { j -> [Int16] in
                let value = Int16(16000 * sin(Double(i * 128 + j) * 2 * Double.pi * 440 / 48000))
                return [value, -value]
            }.withUnsafeBytes { Data($0) }
        }
        for tcp in [false, true] {
            let server = MacReceiver(directory: root)
            try server.start(host: "127.0.0.1", port: 0)
            defer { server.stop() }
            let sender = RustCoreCastTransport(forceTcpFallback: tcp)
            let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
                desiredMode: .extend, width: 1920, height: 1080, fps: 60, audioEnabled: true)
            var received = [Data]()
            server.onAudio = { received.append($0.data) }
            guard case .welcome = try await sender.connect(device: XCTUnwrap(server.endpoint), request: request,
                                                         eventHandler: { _ in }) else { return XCTFail("Expected Direct") }
            let start = ContinuousClock.now
            for (i, data) in chunks.enumerated() {
                try await Task.sleep(until: start.advanced(by: .microseconds(i * 1_000_000 / 375)), clock: .continuous)
                await sender.sendAudioPacket(EncodedAudioPacket(ptsMs: UInt32(i * 1000 / 375), payload: data))
            }
            for _ in 0..<20 where received.count < 101 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(received.count, 101, "TCP fallback: \(tcp)")
            XCTAssertEqual(received.first, chunks.first)
            // The first short buffer primes immediately. The next second is
            // repacketized into 100 Opus frames, with no missing samples.
            XCTAssertTrue(received.dropFirst().allSatisfy { $0.count == 1920 })
            let pcm = received.dropFirst().reduce(into: Data()) { $0.append($1) }
            let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            let left = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
            let crossings = zip(left, left.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
            XCTAssertEqual(crossings, 440, accuracy: 8)
            XCTAssertGreaterThan(left.max() ?? 0, 8000)
            await sender.disconnect(reason: .userDisconnect)
        }
    }

    func testAudioWorkerDrainsWhileVideoUIIsBlockedAndStopsOnSenderToggle() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MacReceiver(directory: root)
        try server.start(host: "127.0.0.1", port: 0)
        defer { server.stop() }
        let sender = RustCoreCastTransport(forceTcpFallback: true)
        let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
            desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: true)
        let arrived = DispatchSemaphore(value: 0)
        let resumed = DispatchSemaphore(value: 0)
        var frames = 0
        var disabled = false
        server.makeAudioSink = {
            { data, pts in
                if data.count == 512 && pts == 21 { arrived.signal() }
                if data.count == 512 && pts == 42 { resumed.signal() }
            }
        }
        server.onAudioDisabled = { disabled = true }
        server.onVideo = { _, _ in
            let packet = EncodedAudioPacket(ptsMs: 21, payload: Data(count: 512))
            Task.detached { await sender.sendAudioPacket(packet) }
            XCTAssertEqual(arrived.wait(timeout: .now() + 1), .success)
            frames += 1
        }
        guard case .welcome = try await sender.connect(device: XCTUnwrap(server.endpoint), request: request,
                                                      eventHandler: { _ in }) else { return XCTFail("Expected Direct") }
        await sender.sendVideoFrame(EncodedVideoFrame(frameID: 1, ptsMs: 17, isKeyFrame: true,
            isCodecConfig: false, codec: .h264, annexBData: Data([0, 0, 1, 101, 10, 20])))
        for _ in 0..<100 where frames == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(frames, 1)
        try await sender.sendSetAudio(enabled: false)
        for _ in 0..<100 where !disabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(disabled)
        XCTAssertTrue(server.connected)
        try await sender.sendSetAudio(enabled: true)
        for _ in 0..<100 where !server.audioEnabled { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(server.audioEnabled)
        await sender.sendAudioPacket(EncodedAudioPacket(ptsMs: 42, payload: Data(count: 512)))
        XCTAssertEqual(resumed.wait(timeout: .now() + 1), .success)
        await sender.disconnect(reason: .userDisconnect)
    }

    func testDirectServerStartsOnlyOnDemandReceivesAVAndClearsOnDisconnect() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MacReceiver(directory: root)
        XCTAssertNil(server.endpoint)
        try server.start(host: "127.0.0.1", port: 0)
        defer { server.stop() }
        let device = try XCTUnwrap(server.endpoint)
        let sender = RustCoreCastTransport()
        let request = CastHandshakeRequest(clientID: "test", clientName: "private", supportedCodecs: [.h264],
            desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: true)
        var received = Data()
        var audio = Data()
        server.onVideo = { frame, codec in
            XCTAssertEqual(codec, .h264)
            received = frame.data
        }
        server.onAudio = { audio = $0.data }
        guard case .welcome = try await sender.connect(device: device, request: request, eventHandler: { _ in }) else {
            return XCTFail("Failed to start Direct")
        }
        await sender.sendVideoFrame(EncodedVideoFrame(frameID: 7, ptsMs: 25, isKeyFrame: true,
            isCodecConfig: false, codec: .h264, annexBData: Data([0,0,0,1,0x65,1])))
        await sender.sendAudioPacket(EncodedAudioPacket(ptsMs: 26, payload: Data([1,2,3,4])))
        for _ in 0..<100 where received.isEmpty || audio.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(received, Data([0,0,0,1,0x65,1]))
        XCTAssertEqual(audio, Data([1,2,3,4]))
        XCTAssertTrue(server.connected)
        await sender.disconnect(reason: .userDisconnect)
        for _ in 0..<100 where server.connected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(server.connected)
        server.stop()
        XCTAssertNil(server.endpoint)
    }

    func testLocalWebCannotStartReceptionAndProtectsSettings() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = MacReceiver(directory: root)
        defer { receiver.stop() }
        let url = try await receiver.settingsURL()
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertNil(receiver.endpoint)
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(url.port))"))
        var request = URLRequest(url: base.appendingPathComponent("api/v1/config"))
        request.httpMethod = "POST"
        request.setValue(base.absoluteString, forHTTPHeaderField: "Origin")
        request.httpBody = Data(#"{"name":"Meeting","presentation":"standby","diagnostics":true}"#.utf8)
        let (_, denied) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 403)
        request.setValue("Bearer " + (url.fragment ?? ""), forHTTPHeaderField: "Authorization")
        let (_, accepted) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertNil(receiver.endpoint)
        let next = MacReceiver(directory: root)
        XCTAssertEqual(next.settings.name, "Meeting")
        XCTAssertEqual(next.settings.presentation, "standby")
        XCTAssertTrue(next.settings.diagnostics)
        XCTAssertNil(next.endpoint)
    }

    func testReceiverExposesDirectAndDiagnosticsWithoutAdminOrCustomerDetails() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MacReceiver(directory: root)
        try server.start(host: "127.0.0.1", port: 0)
        defer { server.stop() }
        let d = try XCTUnwrap(server.endpoint)
        let webPort = try XCTUnwrap(d.webPort)
        let base = URL(string: "http://127.0.0.1:\(webPort)/api/v1/")!
        let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("bootstrap"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["device_id"] as? String, d.id)
        XCTAssertEqual(json["control_port"] as? Int, Int(d.port))
        XCTAssertEqual(json["cast_state"] as? String, "IDLE")
        XCTAssertNil(json["active_caster"])
        XCTAssertNil(json["diagnostics_only"])
        let (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent("config"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        let first = try await QualityBridge.check(d, full: false)
        XCTAssertTrue(first.reachable)
        XCTAssertFalse(first.canTest)
        var config = server.settings
        config.diagnostics = true
        try server.save(config)
        let after = try await QualityBridge.check(d, full: false)
        XCTAssertTrue(after.canTest)
        XCTAssertFalse(after.localOnly)
    }

    func testBusySendingBlocksEvenWhenLastWinsAndRejectsOwnEndpoint() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = MacReceiver(directory: root)
        try receiver.start(host: "127.0.0.1", port: 0)
        defer { receiver.stop() }
        let d = try XCTUnwrap(receiver.endpoint)
        let list = DeviceDiscoveryRegistry()
        list.excludeReceiver(d)
        list.upsertBonjourDevice(d, serviceKey: "my-service")
        XCTAssertNil(list.resolveLockedDevice(id: d.id))
        XCTAssertTrue(list.isSelf(host: d.host, port: d.port))
        receiver.setSending(true)
        let sender = RustCoreCastTransport()
        let req = CastHandshakeRequest(clientID: "test", clientName: "test", desiredMode: .mirror,
            width: 1280, height: 720, audioEnabled: false)
        guard case .rejected = try await sender.connect(device: d, request: req, eventHandler: { _ in }) else {
            return XCTFail("Sending must reserve the display")
        }
        receiver.setSending(false)
        guard case .welcome = try await sender.connect(device: d, request: req, eventHandler: { _ in }) else {
            return XCTFail("Idle server must accept new requests")
        }
        await sender.disconnect(reason: .userDisconnect)
    }

    func testSettingsPageRenamesAdvertisedServiceAndEnforcesPinWithoutLeakingPin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = MacReceiver(directory: root)
        try receiver.start(host: "127.0.0.1", port: 0)
        defer { receiver.stop() }
        let url = try await receiver.settingsURL()
        let (page, res) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((res as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("QuickScreen"))
        var settings = receiver.settings
        settings.name = "Meeting Room"
        settings.pin = "3662"
        settings.policy = .firstLocked
        try receiver.save(settings)
        let d = try XCTUnwrap(receiver.endpoint)
        XCTAssertEqual(d.roomName, "Meeting Room")
        XCTAssertTrue(d.requiresPin)
        XCTAssertEqual(d.preemptionPolicy, .firstLocked)
        let sender = RustCoreCastTransport()
        let req = CastHandshakeRequest(clientID: "test", clientName: "private", desiredMode: .extend,
            width: 1280, height: 720, audioEnabled: false)
        guard case .pinChallenge = try await sender.connect(device: d, request: req, eventHandler: { _ in }) else {
            return XCTFail("Missing PIN challenge")
        }
        _ = try await sender.submitPin("3662")
        let address = URL(string: "http://127.0.0.1:\(try XCTUnwrap(d.webPort))/api/v1/bootstrap")!
        let (body, _) = try await URLSession.shared.data(from: address)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("3662"))
        await sender.disconnect(reason: .userDisconnect)
    }

    func testBonjourFindsRealMacReceiverAndRemovesItOnStop() async throws {
        guard ProcessInfo.processInfo.environment["QS_LAN_TEST"] == "1" else { throw XCTSkip("Local network opt-in") }
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MacReceiver(directory: root)
        let list = DeviceDiscoveryRegistry()
        list.startBonjourScan()
        defer { list.stopBonjourScan(); server.stop() }
        var config = server.settings
        config.name = "QuickScreen LAN Test"
        config.pin = "3176"
        try server.save(config)
        try server.startLAN()
        let d = try XCTUnwrap(server.endpoint)
        for _ in 0..<100 where list.resolveLockedDevice(id: d.id) == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        let found = try XCTUnwrap(list.resolveLockedDevice(id: d.id))
        XCTAssertEqual(found.roomName, config.name)
        XCTAssertEqual(found.port, d.port)
        XCTAssertTrue(found.requiresPin)
        let probe = try await QualityBridge.check(found, full: false)
        XCTAssertTrue(probe.reachable)
        server.stop()
        for _ in 0..<50 where list.resolveLockedDevice(id: d.id) != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(list.resolveLockedDevice(id: d.id))
    }

    func testSilentReceiverDisplaysSyntheticFrameThenClearsWindow() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let receiver = MacReceivingSession(directory: root, display: display)
        XCTAssertFalse(receiver.enabled)
        try receiver.start(host: "127.0.0.1", port: 0)
        defer { receiver.stop() }
        let d = try XCTUnwrap(receiver.service.endpoint)
        XCTAssertNil(display.window)
        let sender = RustCoreCastTransport(forceTcpFallback: true)
        let req = CastHandshakeRequest(clientID: "test", clientName: "private",
            supportedCodecs: [.h264], desiredMode: .appWindow, width: 1280, height: 720, fps: 30, audioEnabled: false)
        guard case .welcome = try await sender.connect(device: d, request: req, eventHandler: { _ in }) else {
            return XCTFail("Expected Direct")
        }
        for _ in 0..<50 where display.window == nil { try await Task.sleep(for: .milliseconds(20)) }
        let loading = display.window?.contentView?.layer?.sublayers?.first { $0.name == "VideoStartupBackground" }
        XCTAssertNotNil(loading)
        let data = try QualityBridge.sample()
        var pos = 0
        for i in 0..<6 {
            let size = data[pos..<(pos + 4)].reduce(0) { $0 * 256 + Int($1) }
            pos += 4
            await sender.sendVideoFrame(EncodedVideoFrame(frameID: UInt32(i + 1), ptsMs: UInt32(33*i),
                isKeyFrame: i == 0, isCodecConfig: false, codec: .h264, annexBData: data.subdata(in: pos..<(pos+size))))
            pos += size
            try await Task.sleep(for: .milliseconds(33))
        }
        for _ in 0..<60 where receiver.frameCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(receiver.frameCount, 0)
        XCTAssertNil(loading?.superlayer)
        XCTAssertNotNil(display.window)
        XCTAssertFalse(receiver.status.contains("private"))
        XCTAssertTrue(display.debugText.isEmpty)
        var config = receiver.service.settings
        config.debug = true
        try receiver.service.save(config)
        XCTAssertTrue(display.debugText.contains("QuickScreen Direct · 应用窗口"))
        XCTAssertTrue(display.debugText.contains("视频链路: 视频 TCP/TLS · 127.0.0.1:"))
        XCTAssertTrue(display.debugText.contains(" → 127.0.0.1:\(d.port)"))
        XCTAssertFalse(display.debugText.contains("音频通道:"))
        XCTAssertTrue(display.debugText.contains("H.264"))
        XCTAssertTrue(display.debugText.contains("关键帧 1"))
        XCTAssertFalse(display.debugText.contains("private"))
        let first = display.debugText
        try await Task.sleep(for:.milliseconds(1150))
        XCTAssertNotEqual(first, display.debugText)
        XCTAssertTrue(display.debugText.contains("NACK 0"))
        XCTAssertTrue(display.debugText.contains("已渲染帧 " + String(receiver.frameCount)))
        await sender.disconnect(reason: .userDisconnect)
        for _ in 0..<60 where display.window != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(display.window)
        XCTAssertTrue(display.debugText.isEmpty)
        XCTAssertTrue(receiver.enabled)
    }

    func testStandbyReturnsAfterPrivacyStopAndLockNeverRestartsClosedServer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let receiver = MacReceivingSession(directory: root, display: display)
        var value = receiver.service.settings
        value.presentation = "standby"
        value.dlna = false
        value.airPlay = false
        try receiver.service.save(value)
        XCTAssertNil(display.window)
        try receiver.start(host: "127.0.0.1", port: 0)
        XCTAssertNotNil(display.window)
        receiver.pauseForLock()
        XCTAssertFalse(receiver.enabled)
        XCTAssertNil(display.window)
        try receiver.resumeAfterLock()
        XCTAssertTrue(receiver.enabled)
        XCTAssertNotNil(display.window)
        receiver.pauseForLock()
        receiver.stop()
        try receiver.resumeAfterLock()
        XCTAssertFalse(receiver.enabled)
        XCTAssertNil(display.window)
    }
    func testSecondaryProtocolsRespectPINAndOutgoingCast() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_LAN_TEST"] == "1")
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        try s.start()
        XCTAssertNotNil(s.dlna.controlURL)
        if s.air.isAvailable { XCTAssertTrue(s.air.isRunning) }
        var config = s.service.settings
        config.pin = "1234"
        try s.service.save(config)
        XCTAssertNil(s.dlna.controlURL)
        XCTAssertFalse(s.air.isRunning)
        config.pin = nil
        try s.service.save(config)
        XCTAssertNotNil(s.dlna.controlURL)
        s.setSending(true)
        XCTAssertNil(s.dlna.controlURL)
        XCTAssertFalse(s.air.isRunning)
        s.setSending(false)
        XCTAssertNotNil(s.dlna.controlURL)
        s.stop()
        XCTAssertNil(s.dlna.controlURL)
        XCTAssertFalse(s.air.isRunning)
    }
    func testFullCheckDecodesSyntheticFramesOffscreen() async throws {
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        var config = s.service.settings
        config.diagnostics = true
        try s.service.save(config)
        try s.start(host: "127.0.0.1", port: 0)
        let device = try XCTUnwrap(s.service.endpoint)
        let quick = try await QualityBridge.check(device, full: false)
        XCTAssertTrue(quick.canTest)
        let fingerprint = try XCTUnwrap(quick.verifiedFingerprint)
        let result = try await QualityBridge.check(device, full: true, fingerprint: fingerprint)
        XCTAssertTrue(result.detail.contains("60/60"), result.detail)
        XCTAssertNil(s.display.window)
        XCTAssertTrue(s.source.isEmpty)
    }
    func testPresentationChangesAndDynamicPinAreAppliedSafely() async throws {
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        let url = try await s.service.settingsURL()
        let origin = "http://127.0.0.1:\(try XCTUnwrap(url.port))"
        var request = URLRequest(url: URL(string: origin + "/api/v1/config")!)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("Bearer " + (url.fragment ?? ""), forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"aspect":"fill","volume":22,"muted":true,"template":"meeting","dynamicPin":true,"presentation":"standby","wallpaperInterval":15}"#.utf8)
        let (_, accepted) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(s.enabled)
        try s.start(host: "127.0.0.1", port: 0)
        XCTAssertEqual(s.display.aspect, "fill")
        XCTAssertTrue(s.player.muted)
        XCTAssertEqual(s.playback.volume, 0.22, accuracy: 0.01)
        XCTAssertEqual(s.display.wallpaperInterval, 15)
        XCTAssertTrue(s.service.endpoint?.requiresPin == true)
        request.httpBody = Data(#"{"volume":101}"#.utf8)
        let (_, invalid) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((invalid as? HTTPURLResponse)?.statusCode, 400)
        s.display.onStop?()
        XCTAssertNil(s.display.window)
        XCTAssertTrue(s.enabled)
    }
    func testPresentationNetworkChangeDropsOldEndpointAndRequiresIntentToResume() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_LAN_TEST"] == "1")
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        var config = s.service.settings
        config.airPlay = false
        config.dlna = false
        try s.service.save(config)
        try s.start()
        let d = try XCTUnwrap(s.service.endpoint)
        s.networkChanged(address: nil)
        XCTAssertFalse(s.enabled)
        XCTAssertTrue(s.waitingForNetwork)
        s.networkChanged(address: d.host)
        XCTAssertEqual(s.service.endpoint?.id, d.id)
        s.pauseForLock()
        s.networkChanged(address: d.host)
        XCTAssertFalse(s.enabled)
        s.stop()
        s.networkChanged(address: d.host)
        XCTAssertFalse(s.enabled)
    }
    func testPresentationRotationControlsAndInvalidSettingsFailClosed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let rx = MacReceiver(directory: root)
        let url = try await rx.settingsURL()
        let origin = "http://127.0.0.1:\(try XCTUnwrap(url.port))"
        var request = URLRequest(url: URL(string: origin + "/api/v1/config")!)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("Bearer " + (url.fragment ?? ""), forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"wallpaper4K":false,"wallpaperHDR":false,"wallpaperMotion":"breathe","standbyClock":false,"standbyGuide":false,"standbyDate":false}"#.utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(response["wallpaperMotion"] as? String, "breathe")
        XCTAssertEqual(response["standbyGuide"] as? Bool, false)
        request.httpBody = Data(#"{"wallpaperMotion":"unknown"}"#.utf8)
        let (_, error) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((error as? HTTPURLResponse)?.statusCode, 400)
        rx.stop()
        try Data("broken".utf8).write(to: root.appendingPathComponent("settings.json"))
        let next = MacReceiver(directory: root)
        XCTAssertThrowsError(try next.start(host: "127.0.0.1", port: 0))
        XCTAssertNil(next.endpoint)
    }
    func testManagementRequiresMatchingIdentityAndExplicitWebCapability() throws {
        let d = DiscoveredDevice(id: "known", roomName: "Test", host: "192.168.8.19", port: 9870, webPort: 9980)
        func destination(_ json: String) throws -> URL? {
            let probe = try JSONDecoder().decode(BootstrapProbeMetadata.self, from: Data(json.utf8))
            return probe.managementURL(for: d)
        }
        XCTAssertNil(try destination(#"{"device_id":"other","web_port":9980,"auth_required":true}"#))
        XCTAssertNil(try destination(#"{"device_id":"known","web_port":9980,"platform":"macos"}"#))
        XCTAssertNil(try destination(#"{"device_id":"known","web_port":9981,"auth_required":true}"#))
        XCTAssertNil(try destination(#"{"device_id":"known","web_port":9980,"diagnostics_only":true,"auth_required":false}"#))
        XCTAssertEqual(try destination(#"{"device_id":"known","web_port":9980,"control_port":9870,"auth_required":true}"#)?.absoluteString, "http://192.168.8.19:9980/")
    }

    func testLocalPrivacyStopClosesAllListenersButPreservesOutgoingRole() async throws {
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        try s.start(host: "127.0.0.1", port: 0)
        s.setSending(true)
        let url = try await s.service.settingsURL()
        let origin = "http://127.0.0.1:\(try XCTUnwrap(url.port))"
        var request = URLRequest(url: URL(string: origin + "/api/v1/stop")!)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.httpBody = Data("{}".utf8)
        let (_, denied) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 403)
        XCTAssertTrue(s.enabled)
        request.setValue("Bearer " + (url.fragment ?? ""), forHTTPHeaderField: "Authorization")
        let (_, accepted) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(s.enabled)
        XCTAssertTrue(s.service.sending)
        XCTAssertNil(s.display.window)
        XCTAssertFalse(s.remote.isActive)
    }
    func testTransferFromAirPlayClearsLastPictureBeforeDirectHasData() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["QS_LAN_TEST"] == "1")
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        try XCTSkipUnless(s.air.isAvailable)
        defer { s.stop(); try? FileManager.default.removeItem(at: root) }
        try s.start()
        let endpoint = try XCTUnwrap(s.service.endpoint)
        let sample = try QualityBridge.sample()
        let size = sample.prefix(4).reduce(0) { $0 * 256 + Int($1) }
        s.air.onVideo?(sample.subdata(in: 4..<(4 + size)), true, 0)
        for _ in 0..<75 where s.frameCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(s.display.pictureSize)
        _ = try s.remote.issue(for: s)
        let direct = RustCoreCastTransport()
        let hello = CastHandshakeRequest(clientID: "two", clientName: "two", desiredMode: .mirror,
                                         width: 1280, height: 720, audioEnabled: false)
        guard case .welcome = try await direct.connect(device: endpoint, request: hello, eventHandler: { _ in }) else {
            return XCTFail("lastWins must permit a valid replacement")
        }
        for _ in 0..<75 where s.source != "Direct" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(s.source, "Direct")
        XCTAssertNil(s.display.pictureSize)
        XCTAssertFalse(s.remote.isActive)
        await direct.disconnect(reason: .userDisconnect)
    }
    func testTVStandbyDefaultsValidationPersistenceAndBroadcastOverride() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = MacReceiver(directory: root)
        defer { receiver.stop() }
        var config = receiver.settings
        XCTAssertEqual(config.titleFontSizeSp, 32)
        XCTAssertEqual(config.panelWidthPct, 38)
        XCTAssertEqual(config.wallpaperInterval, 15)
        config.customBroadcastName = "Conference"
        config.roomFontSizeSp = 44
        config.wifiPassword = "secret-wifi"
        try receiver.save(config)
        XCTAssertEqual(MacReceiver(directory: root).settings, config)
        try receiver.start(host: "127.0.0.1", port: 0)
        XCTAssertEqual(receiver.endpoint?.roomName, "Conference")
        config.panelMarginLeftDp = 97
        XCTAssertThrowsError(try receiver.save(config))
        config.panelMarginLeftDp = 10
        config.qrSizeDp = 181
        XCTAssertThrowsError(try receiver.save(config))
        let url = try await receiver.settingsURL()
        var req = URLRequest(url: url.appendingPathComponent("api/v1/status"))
        req.httpMethod = "POST"
        req.setValue("Bearer " + url.fragment!, forHTTPHeaderField: "Authorization")
        req.setValue("http://127.0.0.1:\(url.port!)", forHTTPHeaderField: "Origin")
        let (data, _) = try await URLSession.shared.data(for: req)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        XCTAssertEqual(fields["hasWifiPassword"] as? Bool, true)
        XCTAssertNil(fields["wifiPassword"])
    }
    func testTVMediaLibraryAndPublicGuideAreSeparated() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MacReceiver(directory: root)
        try server.start(host: "127.0.0.1", port: 0)
        defer { server.stop() }
        let admin = try await server.settingsURL()
        func media(_ method: String, _ route: String, _ body: Data? = nil, status: Int = 200) async throws -> Data {
            var req = URLRequest(url: admin.appendingPathComponent("api/v1/media/" + route))
            req.httpMethod = method
            req.httpBody = body
            req.setValue("Bearer " + admin.fragment!, forHTTPHeaderField: "Authorization")
            if method != "GET" { req.setValue("http://127.0.0.1:\(admin.port!)", forHTTPHeaderField: "Origin") }
            let (data, response) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status, route)
            return data
        }
        let png = try await media("GET", "qr")
        XCTAssertTrue(png.starts(with: [137,80,78,71]))
        _ = try await media("POST","wallpapers",Data("not an image".utf8),status:400)
        let result = try await media("POST","wallpapers",png)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
        let id = try XCTUnwrap((json["wallpaperIDs"] as? [String])?.first)
        let page = try XCTUnwrap(URL(string: json["guideURL"] as? String ?? ""))
        let (data, response) = try await URLSession.shared.data(from: page)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        let html = String(decoding:data,as:UTF8.self)
        XCTAssertTrue(html.contains("QuickScreen Mac"))
        XCTAssertFalse(html.contains(admin.fragment!))
        let thumb = try await media("GET","thumbnail/" + id)
        XCTAssertTrue(thumb.starts(with: [137,80,78,71]))
        _ = try await media("POST","logo",png)
        let noise = try XCTUnwrap(CIFilter(name:"CIRandomGenerator")?.outputImage)
        let jpeg = try XCTUnwrap(CIContext().jpegRepresentation(
            of: noise.cropped(to: CGRect(x:0, y:0, width:1280, height:720)),
            colorSpace: CGColorSpaceCreateDeviceRGB()))
        XCTAssertGreaterThan(jpeg.count,65536)
        let more = try await media("POST","wallpapers",jpeg)
        let both = try XCTUnwrap(JSONSerialization.jsonObject(with: more) as? [String:Any])
        let ids = try XCTUnwrap(both["wallpaperIDs"] as? [String])
        XCTAssertEqual(ids.count,2)
        let lastPreview = try await media("GET","thumbnail/" + ids[1])
        let previewImage = try XCTUnwrap(CIImage(data:lastPreview))
        XCTAssertLessThanOrEqual(previewImage.extent.width,480)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(server.wallpaperURLs.last)),jpeg)
        _ = try await media("POST","wallpapers/order",JSONEncoder().encode(["ids":[id,id]]),status:400)
        _ = try await media("POST","wallpapers/order",JSONEncoder().encode(["ids":Array(ids.reversed())]))
        XCTAssertEqual(MacReceiver(directory:root).wallpaperURLs.map(\.lastPathComponent),Array(ids.reversed()))
        _ = try await media("DELETE","wallpapers/" + id)
        _ = try await media("GET","thumbnail/" + id,status:404)
        _ = try await media("DELETE","logo")
        XCTAssertNil(server.logoURL)
    }
    func testTVWebStyleAndLogoReachReceiverWindowWithoutReopening() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present:false))
        try s.start(host:"127.0.0.1",port:0)
        defer { s.stop() }
        var config = s.service.settings
        config.titleFontSizeSp = 51
        config.infoAlign = "center"
        config.wallpaperInterval = 0
        config.wifiPassword = "guest"
        config.customBroadcastName = "Studio"
        try s.service.save(config)
        XCTAssertEqual(s.display.standbyStyle.titleFontSizeSp,51)
        XCTAssertEqual(s.display.standbyStyle.infoAlign,"center")
        XCTAssertEqual(s.display.wallpaperInterval,0)
        XCTAssertEqual(s.display.standbyManagementURL?.path,"/guide")
        let admin = try await s.service.settingsURL()
        var req = URLRequest(url:admin.appendingPathComponent("api/v1/media/qr"))
        req.setValue("Bearer " + admin.fragment!, forHTTPHeaderField:"Authorization")
        let (png,_) = try await URLSession.shared.data(for:req)
        req.httpMethod = "POST"
        req.setValue("http://127.0.0.1:\(admin.port!)",forHTTPHeaderField:"Origin")
        req.httpBody = png
        for path in ["logo","wallpapers"] {
            req.url = admin.appendingPathComponent("api/v1/media/" + path)
            let (_,response) = try await URLSession.shared.data(for:req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        }
        XCTAssertNotNil(s.display.standbyLogo)
        XCTAssertEqual(s.display.standbyWallpaperURLs.count,1)
        XCTAssertEqual(s.display.standbyWallpaperURLs,s.service.wallpaperURLs)
    }
    func testTVSystemPortsAndDisplaySleepFollowReceiverLifecycle() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop() }
        try s.start(host: "127.0.0.1", port: 0)
        var config = s.service.settings
        XCTAssertTrue(config.keepScreenOn)
        XCTAssertFalse(s.display.preventingSleep)
        XCTAssertEqual(config.controlPort,9870)
        XCTAssertEqual(config.webPort,9980)
        let live = try XCTUnwrap(s.service.endpoint)
        config.controlPort = 1023
        XCTAssertThrowsError(try s.service.save(config))
        config.controlPort = live.port
        config.webPort = live.port
        XCTAssertThrowsError(try s.service.save(config))
        config.webPort = try XCTUnwrap(live.webPort)
        config.keepScreenOn = false
        try s.service.save(config)
        XCTAssertFalse(s.display.standbyStyle.keepScreenOn)
        XCTAssertEqual(live.port,s.service.endpoint?.port)
        let guide = try XCTUnwrap(s.service.guideURL)
        let (_, response) = try await URLSession.shared.data(from:guide)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        s.stop()
        let reopened = MacReceiver(directory:root)
        defer { reopened.stop() }
        XCTAssertNil(reopened.endpoint)
        try reopened.start(host:"127.0.0.1")
        XCTAssertEqual(reopened.endpoint?.port,live.port)
        XCTAssertEqual(reopened.endpoint?.webPort,live.webPort)
    }
}

extension MacReceiverTests {
    func testDisplayDefaultsMigrateAndPersistWithoutEnablingReception() throws {
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file = root.appendingPathComponent("settings.json")
        for legacy in ["silent","fullscreen","standby"] {
            try Data("{\"presentation\":\"\(legacy)\"}".utf8).write(to:file)
            let service = MacReceiver(directory:root)
            var config = service.settings
            XCTAssertEqual(config.showStandby,legacy == "standby")
            XCTAssertEqual(config.preferredDisplayMode,legacy == "silent" ? .window : .fullscreen)
            for mode in MacReceiver.DisplayMode.allCases {
                config.preferredDisplayMode = mode
                for show in [true,false] {
                    config.showStandby = show
                    try service.save(config)
                    let reopened = MacReceiver(directory:root)
                    XCTAssertFalse(reopened.configurationInvalid)
                    XCTAssertNil(reopened.endpoint)
                    XCTAssertEqual(reopened.settings.showStandby,show)
                    XCTAssertEqual(reopened.settings.preferredDisplayMode,mode)
                }
            }
        }
    }
}
