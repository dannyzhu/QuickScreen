import XCTest
import AVFoundation
@testable import QuickScreenSystem

final class MacDLNATests: XCTestCase {
    @MainActor
    func testDeviceDescriptionAndShutdown() async throws {
        let receiver = MacDLNA(player: ReceiverPlayer())
        try receiver.start(name: "A & B", host: "127.0.0.1", id: "room-test")
        defer { receiver.stop() }
        let url = try XCTUnwrap(receiver.controlURL)
        let (data, _) = try await URLSession.shared.data(from: url)
        let xml = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(xml.contains("<friendlyName>A &amp; B</friendlyName>"))
        XCTAssertTrue(xml.contains("urn:schemas-upnp-org:device:MediaRenderer:1"))
        for service in ["AVTransport","RenderingControl","ConnectionManager"] {
            XCTAssertTrue(xml.contains("urn:schemas-upnp-org:service:\(service):1"))
            let path = "/dlna/scpd/\(service.lowercased()).xml"
            XCTAssertTrue(xml.contains("<SCPDURL>\(path)</SCPDURL>"))
            let (scpd, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: path, relativeTo: url)))
            XCTAssertTrue(String(decoding: scpd, as: UTF8.self).contains("<actionList>"))
        }
        receiver.stop()
        XCTAssertNil(receiver.controlURL)
        do {
            _ = try await URLSession.shared.data(from: url)
            XCTFail("Listener still open")
        } catch {}
    }
}

@MainActor
func soap(_ receiver: MacDLNA, _ action: String, _ arguments: String = "",
                  service: String = "AVTransport", expected: Int = 200) async throws -> String {
    let base = try XCTUnwrap(receiver.controlURL)
    let urn = "urn:schemas-upnp-org:service:\(service):1"
    var request = URLRequest(url: try XCTUnwrap(URL(string: "/dlna/control/\(service.lowercased())", relativeTo: base)))
    request.httpMethod = "POST"
    request.setValue("\"\(urn)#\(action)\"", forHTTPHeaderField: "SOAPAction")
    request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data("""
    <?xml version="1.0"?>
    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
    <u:\(action) xmlns:u="\(urn)"><InstanceID>0</InstanceID>\(arguments)</u:\(action)>
    </s:Body></s:Envelope>
    """.utf8)
    let (body, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, expected, action)
    return String(decoding: body, as: UTF8.self)
}

extension MacDLNATests {
    @MainActor
    func testRendererRefusesPINProtectedAndUnsafeMedia() async throws {
        let player = ReceiverPlayer()
        let receiver = MacDLNA(player: player)
        try receiver.start(name: "Test", host: "127.0.0.1", id: "test")
        defer { receiver.stop() }
        receiver.allowed = { false }
        let reject = try await soap(receiver, "SetAVTransportURI", "<CurrentURI>http://127.0.0.1/test.mp4</CurrentURI>", expected: 500)
        XCTAssertTrue(reject.contains("<errorCode>701</errorCode>"))
        receiver.allowed = { true }
        let unsafe = try await soap(receiver, "SetAVTransportURI", "<CurrentURI>file:///etc/hosts</CurrentURI>", expected: 500)
        XCTAssertTrue(unsafe.contains("<errorCode>714</errorCode>"))
        XCTAssertFalse(player.isActive)
    }
}

extension MacDLNATests {
    @MainActor
    func testControlRealStreamAndRejectStaleController() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        p.muted = true
        let receiver = MacDLNA(player: p)
        try receiver.start(name: "Test", host: "127.0.0.1", id: "abc")
        receiver.allowTakeover = { false }
        var ownership: [Bool] = []
        p.onStart = { [weak receiver] in ownership.append(receiver?.ownsStream == true) }
        defer { p.stop(); receiver.stop(); layer.player = nil }
        let info = try await soap(receiver, "GetProtocolInfo", service: "ConnectionManager")
        XCTAssertTrue(info.contains("video/mp4"))
        let uri = "<CurrentURI>\(media.url.absoluteString)?token=masked</CurrentURI>"
        _ = try await soap(receiver, "SetAVTransportURI", uri)
        _ = try await soap(receiver, "Play", "<Speed>1</Speed>")
        for _ in 0..<40 where p.position == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(p.position, 0)
        _ = try await soap(receiver, "Pause")
        let paused = try await soap(receiver, "GetTransportInfo")
        XCTAssertTrue(paused.contains("<CurrentTransportState>PAUSED_PLAYBACK</CurrentTransportState>"))
        _ = try await soap(receiver, "Seek", "<Unit>REL_TIME</Unit><Target>0:00:05</Target>")
        for _ in 0..<20 where p.position < 4.8 { try await Task.sleep(for: .milliseconds(50)) }
        let position = try await soap(receiver, "GetPositionInfo")
        XCTAssertTrue(position.contains("00:00:05"))
        XCTAssertFalse(position.contains("masked"))
        _ = try await soap(receiver, "SetVolume", "<DesiredVolume>29</DesiredVolume>", service: "RenderingControl")
        XCTAssertEqual(p.volume, 0.29, accuracy: 0.01)
        _ = try await soap(receiver, "Play", "<Speed>3/2</Speed>")
        XCTAssertEqual(p.rate, 1.5)
        _ = try await soap(receiver, "Stop")
        XCTAssertFalse(p.isActive)
        _ = try await soap(receiver, "SetAVTransportURI", uri)
        p.play(media.url)
        _ = try await soap(receiver, "Stop", expected: 500)
        XCTAssertEqual(ownership, [true, true, false])
        XCTAssertTrue(p.isActive)
    }
}

extension MacDLNATests {
    @MainActor
    func testSSDPDiscoveryOverLoopbackUDP() async throws {
        try await discover("127.0.0.1")
    }

    @MainActor
    func testSSDPDiscoveryOnMulticastGroup() async throws {
        try await discover("239.255.255.250")
    }

    @MainActor
    private func discover(_ host: String) async throws {
        // Other renderers can share UDP 1900. Isolate unicast because
        // SO_REUSEPORT only delivers a unicast query to one listener.
        let receiver = MacDLNA(player: ReceiverPlayer(), discoveryPort: host == "127.0.0.1" ? 0 : 1900)
        try receiver.start(name: "Synthetic", host: "127.0.0.1", id: "ssdp-123")
        defer { receiver.stop() }
        let location = try XCTUnwrap(receiver.controlURL).absoluteString
        let target = "urn:schemas-upnp-org:device:MediaRenderer:1"
        let port = try XCTUnwrap(receiver.boundDiscoveryPort)
        if host != "127.0.0.1" { XCTAssertEqual(port, 1900) }
        let response = try await Task.detached {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { throw POSIXError(.EMFILE) }
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr(host)
            var lo = in_addr(s_addr: inet_addr("127.0.0.1"))
            guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &lo, 4) == 0 else { throw POSIXError(.ENODEV) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let request = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(target)\r\n\r\n"
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, request, request.utf8.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var bytes = [UInt8](repeating: 0, count: 2048)
            for _ in 0..<8 {
                let count = Darwin.recv(fd, &bytes, bytes.count, 0)
                guard count > 0 else { break }
                let reply = String(decoding: bytes.prefix(count), as: UTF8.self)
                if reply.contains("LOCATION: " + location) { return reply }
            }
            return ""
        }.value
        XCTAssertTrue(response.contains("ST: " + target))
        XCTAssertTrue(response.contains("LOCATION: " + location))
        XCTAssertTrue(response.contains("USN: uuid:"))
    }
}

extension MacDLNATests {
    @MainActor
    func testUnsafeRedirectCannotStartPlayback() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let receiver = MacDLNA(player: player)
        try receiver.start(name: "Test", host: "127.0.0.1", id: "redirect-test")
        defer { receiver.stop() }
        var starts = 0
        player.onStart = { starts += 1 }
        let source = media.url.deletingLastPathComponent().appendingPathComponent("redirect.mp4")
        _ = try await soap(receiver, "SetAVTransportURI", "<CurrentURI>\(source.absoluteString)</CurrentURI>", expected: 500)
        XCTAssertEqual(starts, 0)
    }
}

extension MacDLNATests {
    @MainActor
    func testGENASubscribeRenewAndCancelBoundToPeer() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let receiver = MacDLNA(player: ReceiverPlayer())
        try receiver.start(name: "Test", host: "127.0.0.1", id: "events")
        defer { receiver.stop() }
        let url = try XCTUnwrap(URL(string: "/dlna/event/avtransport", relativeTo: receiver.controlURL))
        func action(_ method: String, _ fields: [String: String]) async throws -> HTTPURLResponse {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.allHTTPHeaderFields = fields
            let (_, response) = try await URLSession.shared.data(for: request)
            return try XCTUnwrap(response as? HTTPURLResponse)
        }
        let bad = try await action("SUBSCRIBE", ["NT":"upnp:event", "CALLBACK":"<http://192.0.2.2:8000/test>"])
        XCTAssertEqual(bad.statusCode, 412)
        let callback = media.url.deletingLastPathComponent().appendingPathComponent("notify")
        let ok = try await action("SUBSCRIBE", ["NT":"upnp:event","CALLBACK":"<\(callback.absoluteString)>"])
        XCTAssertEqual(ok.statusCode, 200)
        let id = try XCTUnwrap(ok.value(forHTTPHeaderField: "SID"))
        let renewed = try await action("SUBSCRIBE", ["SID":id, "TIMEOUT":"Second-180"])
        XCTAssertEqual(renewed.value(forHTTPHeaderField: "TIMEOUT"), "Second-180")
        let last = media.url.deletingLastPathComponent().appendingPathComponent("lastchange")
        for _ in 0..<30 {
            let (body, response) = try await URLSession.shared.data(from: last)
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("STOPPED"))
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let (_, response) = try await URLSession.shared.data(from: last)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let cancelled = try await action("UNSUBSCRIBE", ["SID":id])
        XCTAssertEqual(cancelled.statusCode, 200)
        let stale = try await action("SUBSCRIBE", ["SID":id])
        XCTAssertEqual(stale.statusCode, 412)
    }
}

extension MacDLNATests {
    @MainActor
    func testOneHundredImmediateRestartsDoNotExhaustServicePorts() async throws {
        let receiver = MacDLNA(player: ReceiverPlayer())
        defer { receiver.stop() }
        for _ in 0..<100 {
            try receiver.start(name: "Stress", host: "127.0.0.1", id: "stress")
            XCTAssertNotNil(receiver.controlURL)
            receiver.stop()
            XCTAssertNil(receiver.controlURL)
        }
    }
}
