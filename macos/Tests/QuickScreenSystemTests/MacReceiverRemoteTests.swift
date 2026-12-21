import WebKit
import Foundation
import XCTest
@testable import QuickScreenSystem

@MainActor
final class MacReceiverRemoteTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func request(_ invite: URL, _ path: String, token: String? = nil, body: [String: Any]? = nil,
                         origin: String? = nil, status: Int = 200) async throws -> Data {
        let base = "http://\(try XCTUnwrap(invite.host)):\(try XCTUnwrap(invite.port))"
        var req = URLRequest(url: try XCTUnwrap(URL(string: base + path)))
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.setValue(origin ?? base, forHTTPHeaderField: "Origin")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, status)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        return data
    }

    private let claim = "/api/v1/remote/claim"
    private let state = "/api/v1/remote/state"
    private let command = "/api/v1/remote/command"

    func testOnlyAnActiveSessionCanIssueOneSingleUseGrant() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        let remote = MacReceiverRemote()
        defer { remote.revoke(); s.stop() }
        XCTAssertThrowsError(try remote.issue(for: s))
        try s.start(host: "127.0.0.1", port: 0)
        XCTAssertThrowsError(try remote.issue(for: s))
        s.service.onStart?()
        let invite = try remote.issue(for: s)
        XCTAssertTrue(remote.isActive)
        XCTAssertNil(invite.query)
        let ticket = try XCTUnwrap(invite.fragment)
        let page = try await request(invite, "/")
        let html = String(decoding: page, as: UTF8.self)
        XCTAssertFalse(html.contains(ticket))
        XCTAssertTrue(html.contains("history.replaceState"))
        _ = try await request(invite, claim, body: ["ticket": ticket], origin: "https://example.invalid", status: 403)
        _ = try await request(invite, state, token: ticket, status: 401)
        let data = try await request(invite, claim, body: ["ticket": ticket])
        let grant = try XCTUnwrap(JSONDecoder().decode([String:String].self, from: data)["token"])
        XCTAssertNotEqual(grant, ticket)
        XCTAssertNil(remote.url)
        XCTAssertTrue(remote.isActive)
        _ = try await request(invite, claim, body: ["ticket": ticket], status: 401)
        _ = try await request(invite, state, token: grant)
        remote.revoke()
        XCTAssertFalse(remote.isActive)
        do {
            _ = try await request(invite, state, token: grant)
            XCTFail("The revoked listener still answered")
        } catch is URLError {}
    }

    private func redeem(_ invite: URL) async throws -> String {
        let data = try await request(invite, claim, body: ["ticket": try XCTUnwrap(invite.fragment)])
        return try XCTUnwrap(JSONDecoder().decode([String:String].self, from: data)["token"])
    }

    func testDirectOnlyAllowsSafeControlsAndEnds() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        let remote = MacReceiverRemote()
        defer { remote.revoke(); s.stop() }
        try s.start(host: "127.0.0.1", port: 0)
        s.service.onStart?()
        let invite = try remote.issue(for: s)
        let grant = try await redeem(invite)
        let snapshot = try await request(invite, state, token: grant)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        XCTAssertEqual(Set(values.keys), ["media", "volume", "muted", "aspect"])
        XCTAssertEqual(values["media"] as? Bool, false)
        _ = try await request(invite, "/api/v1/auth/login", token: grant, body: [:], status: 404)
        _ = try await request(invite, command, token: grant, body: ["action": "pause"], status: 409)
        _ = try await request(invite, command, token: grant, body: ["action": "volume", "value": "-1"], status: 400)
        _ = try await request(invite, command, token: grant, body: ["action": "volume", "value": "0.42"])
        XCTAssertEqual(s.playback.volume, 0.42, accuracy: 0.001)
        _ = try await request(invite, command, token: grant, body: ["action": "mute", "value": "true"])
        XCTAssertTrue(s.playback.muted)
        _ = try await request(invite, command, token: grant, body: ["action": "aspect", "value": "fill"])
        XCTAssertEqual(s.display.aspect, "fill")
        _ = try await request(invite, command, token: grant, body: ["action": "end"])
        XCTAssertTrue(s.source.isEmpty)
        XCTAssertFalse(remote.isActive)
        XCTAssertTrue(s.enabled)
    }

    func testTicketAndGrantExpireAndReplacementRejectsOldGrant() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        let remote = MacReceiverRemote(ticketLifetime: .milliseconds(250), controlLifetime: .milliseconds(250))
        defer { remote.revoke(); s.stop() }
        try s.start(host: "127.0.0.1", port: 0)
        s.service.onStart?()
        try remote.issue(for: s)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(remote.isActive)
        let old = try await redeem(remote.issue(for: s))
        let invite = try remote.issue(for: s)
        let grant = try await redeem(invite)
        XCTAssertNotEqual(old, grant)
        _ = try await request(invite, state, token: old, status: 401)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(remote.isActive)
    }

    func testPhoneWebKitClaimsControlsAndEndsWithoutStoringSecrets() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        defer { s.stop() }
        try s.start(host: "127.0.0.1", port: 0)
        s.service.onStart?()
        let invitation = try s.remote.issue(for: s)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 640), configuration: config)
        defer { view.stopLoading() }
        view.load(URLRequest(url: invitation))
        for _ in 0..<50 where view.isLoading || s.remote.url != nil { try await Task.sleep(for: .milliseconds(100)) }
        guard s.remote.url == nil else { return XCTFail("WebKit did not redeem the invitation") }
        let page = try await view.evaluateJavaScript("""
        [location.hash === "", localStorage.length === 0, sessionStorage.length === 0,
         document.documentElement.scrollWidth <= innerWidth, document.getElementById('media').hidden].every(Boolean)
        """)
        XCTAssertEqual(page as? Bool, true)
        _ = try await view.evaluateJavaScript("document.getElementById('mute').click();true")
        for _ in 0..<40 where !s.playback.muted { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(s.playback.muted)
        _ = try await view.evaluateJavaScript("document.getElementById('end').click();true")
        for _ in 0..<40 where !s.source.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(s.source.isEmpty)
        XCTAssertFalse(s.remote.isActive)
        XCTAssertTrue(s.enabled)
    }

    func testRealPlayerControlsAndRevocationOnSessionChange() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_LAN_TEST"] == "1")
        defer { try? FileManager.default.removeItem(at: directory) }
        let s = MacReceivingSession(directory: directory, display: ReceiverWindow(present: false))
        let clip = try LocalMedia()
        defer { clip.finish(); s.stop() }
        try s.start()
        try FileManager.default.copyItem(at: clip.directory.appendingPathComponent("media.m3u8"),
                                         to: clip.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(clip.url.port))
        let url = try XCTUnwrap(URL(string: "http://localhost:\(port)/master.m3u8"))
        XCTAssertTrue(s.player.playAirPlayPlaylist(url, port: port))
        for _ in 0..<80 where s.player.position < 0.2 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThan(s.player.position, 0.1)
        let invite = try s.remote.issue(for: s)
        let grant = try await redeem(invite)
        let snapshot = try await request(invite, state, token: grant)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        XCTAssertEqual(values["media"] as? Bool, true)
        XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains("localhost"))
        for (action, value) in [("pause", ""), ("seek", "4"), ("volume", "0.4"),
                                ("rate", "1.75"), ("subtitle","-1"), ("height","0")] {
            _ = try await request(invite, command, token: grant, body: ["action": action, "value": value])
        }
        XCTAssertFalse(s.player.isPlaying)
        XCTAssertEqual(s.player.rate, 1.75)
        XCTAssertEqual(s.player.volume, 0.4, accuracy: 0.001)
        for _ in 0..<40 where s.player.position < 3.9 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(s.player.position, 4, accuracy: 0.2)
        for (action, value) in [("startCapture",""), ("rate","-1"), ("seek","nan"), ("height","16"),
                                ("subtitle","9"), ("play","file:///private"), ("aspect","fullScreen")] {
            _ = try await request(invite, command, token: grant, body: ["action": action, "value": value], status: 400)
        }
        _ = try await request(invite, command, token: grant, body: ["action": "resume"])
        XCTAssertTrue(s.player.isPlaying)
        XCTAssertEqual(s.player.player.rate, 1.75)
        s.service.onStart?()
        XCTAssertEqual(s.source, "Direct")
        XCTAssertFalse(s.remote.isActive)
        try s.remote.issue(for: s)
        s.pauseForLock()
        XCTAssertFalse(s.remote.isActive)
    }
}
