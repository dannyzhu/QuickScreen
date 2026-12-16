import Foundation
import Network
import XCTest
@testable import CoreBridge
@testable import QuickScreenKit

/// Minimal real TCP+UDP localhost test receiver bound to ephemeral port 0.
private final class LocalLoopbackReceiver: @unchecked Sendable {
    private let tcpListener: NWListener
    private let udpListener: NWListener
    private let queue = DispatchQueue(label: "com.quickscreen.test.receiver")
    private let lock = NSLock()

    let requiredPin: String?
    var receivedControlTypes: [String] = []
    var receivedVideoPackets: [DecodedMediaPacket] = []
    var receivedTcpFallbackPackets: [DecodedMediaPacket] = []
    private var activeTcpConn: NWConnection?
    private var decoder = WireFrameStreamDecoder()
    private var currentNonce = "test-nonce-77"

    private(set) var tcpPort: UInt16 = 0
    private(set) var udpPort: UInt16 = 0

    init(requiredPin: String? = nil) throws {
        self.requiredPin = requiredPin
        self.tcpListener = try NWListener(using: .tcp, on: .any)
        self.udpListener = try NWListener(using: .udp, on: .any)

        let tcpReady = DispatchSemaphore(value: 0)
        let udpReady = DispatchSemaphore(value: 0)

        tcpListener.newConnectionHandler = { [weak self] conn in
            self?.handleTcpConnection(conn)
        }
        udpListener.newConnectionHandler = { [weak self] conn in
            self?.handleUdpConnection(conn)
        }

        tcpListener.stateUpdateHandler = { state in
            if case .ready = state { tcpReady.signal() }
        }
        udpListener.stateUpdateHandler = { state in
            if case .ready = state { udpReady.signal() }
        }

        tcpListener.start(queue: queue)
        udpListener.start(queue: queue)

        guard tcpReady.wait(timeout: .now() + 5) == .success,
              udpReady.wait(timeout: .now() + 5) == .success,
              let tPort = tcpListener.port?.rawValue,
              let uPort = udpListener.port?.rawValue else {
            throw NSError(domain: "LocalLoopbackReceiver", code: 1)
        }
        self.tcpPort = tPort
        self.udpPort = uPort
    }

    func stop() {
        tcpListener.cancel()
        udpListener.cancel()
        lock.withLock { activeTcpConn?.cancel(); activeTcpConn = nil }
    }

    func sendForceIdr() {
        sendControlJSON(["type": "FORCE_IDR"])
    }

    func sendPreempted(by name: String) {
        sendControlJSON(["type": "PREEMPTED", "by_client_name": name])
    }

    private func sendControlJSON(_ dict: [String: Any]) {
        guard let conn = lock.withLock({ activeTcpConn }),
              let json = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let frame = WireFrameCodec.encode(channel: .control, payload: json)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func handleTcpConnection(_ conn: NWConnection) {
        lock.withLock {
            activeTcpConn = conn
            decoder = WireFrameStreamDecoder()
        }
        conn.start(queue: queue)
        receiveLoop(on: conn)
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let frames = (try? self.lock.withLock { try self.decoder.feed(data) }) ?? []
                for frame in frames {
                    switch frame.channel {
                    case .control:
                        self.handleControlMessage(frame.payload, on: conn)
                    case .mediaFallback:
                        if let pkt = try? MediaPacketCodec.decodePacket(frame.payload) {
                            self.lock.withLock { self.receivedTcpFallbackPackets.append(pkt) }
                        }
                    }
                }
            }
            if !isComplete && error == nil {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func handleControlMessage(_ data: Data, on conn: NWConnection) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else { return }

        lock.withLock { receivedControlTypes.append(type) }

        switch type {
        case "HELLO":
            if requiredPin != nil {
                let msg: [String: Any] = ["type": "CHALLENGE", "nonce": currentNonce, "pin_required": true]
                if let payload = try? JSONSerialization.data(withJSONObject: msg) {
                    conn.send(content: WireFrameCodec.encode(channel: .control, payload: payload), completion: .contentProcessed { _ in })
                }
            } else {
                sendWelcome(on: conn)
            }
        case "AUTH":
            let receivedHmac = obj["pin_hmac"] as? String ?? ""
            if let pin = requiredPin, PinAuth.verifyHmacHex(nonce: currentNonce, pin: pin, expectedHex: receivedHmac) {
                sendWelcome(on: conn)
            } else {
                let msg: [String: Any] = ["type": "REJECT", "code": "INVALID_PIN"]
                if let payload = try? JSONSerialization.data(withJSONObject: msg) {
                    conn.send(content: WireFrameCodec.encode(channel: .control, payload: payload), completion: .contentProcessed { _ in })
                }
            }
        case "RESUME_SESSION":
            let msg: [String: Any] = ["type": "RESUME_OK", "udp_port": Int(udpPort)]
            if let payload = try? JSONSerialization.data(withJSONObject: msg) {
                conn.send(content: WireFrameCodec.encode(channel: .control, payload: payload), completion: .contentProcessed { _ in })
            }
        case "PING":
            let ts = obj["ts_us"] as? UInt64 ?? 0
            let msg: [String: Any] = ["type": "PONG", "ts_us": ts]
            if let payload = try? JSONSerialization.data(withJSONObject: msg) {
                conn.send(content: WireFrameCodec.encode(channel: .control, payload: payload), completion: .contentProcessed { _ in })
            }
        default:
            break
        }
    }

    private func sendWelcome(on conn: NWConnection) {
        let msg: [String: Any] = [
            "type": "WELCOME",
            "session_id": "sess-loopback",
            "session_token": "tok-loopback-secret",
            "selected_codec": "h265",
            "udp_media_port": Int(udpPort),
            "initial_bitrate_kbps": 16000,
            "grace_period_sec": 15
        ]
        if let payload = try? JSONSerialization.data(withJSONObject: msg) {
            conn.send(content: WireFrameCodec.encode(channel: .control, payload: payload), completion: .contentProcessed { _ in })
        }
    }

    private func handleUdpConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveUdpLoop(on: conn)
    }

    private func receiveUdpLoop(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty, let pkt = try? MediaPacketCodec.decodePacket(data) {
                if pkt.header.packetType == .video {
                    self.lock.withLock { self.receivedVideoPackets.append(pkt) }
                }
            }
            if error == nil {
                self.receiveUdpLoop(on: conn)
            }
        }
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TransportEvent] = []

    func record(_ event: TransportEvent) {
        lock.withLock { events.append(event) }
    }

    var all: [TransportEvent] {
        lock.withLock { events }
    }
}

final class SwiftCastTransportTests: XCTestCase {
    func testLiveSocketHandshakePinAuthStreamingSwitchModeAndPreemption() async throws {
        let receiver = try LocalLoopbackReceiver(requiredPin: "4829")
        defer { receiver.stop() }

        let transport = SwiftCastTransport()
        let recorder = EventRecorder()

        let device = DiscoveredDevice(
            id: "qs-local",
            roomName: "Loopback TV",
            host: "127.0.0.1",
            port: receiver.tcpPort
        )
        let req = CastHandshakeRequest(
            clientID: "mac-test",
            clientName: "Test Mac",
            desiredMode: .extend,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: true
        )

        let outcome = try await transport.connect(device: device, request: req) { event in
            recorder.record(event)
        }
        XCTAssertEqual(outcome, .pinChallenge(nonce: "test-nonce-77"))

        let welcome = try await transport.submitPin("4829")
        XCTAssertEqual(welcome.sessionID, "sess-loopback")
        XCTAssertEqual(welcome.selectedCodec, .h265)
        XCTAssertEqual(welcome.udpMediaPort, receiver.udpPort)

        // Stream a real Annex-B video frame over UDP
        let frame = EncodedVideoFrame(
            frameID: 7,
            ptsMs: 123,
            isKeyFrame: true,
            codec: .h265,
            annexBData: Data([0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0xAA, 0xBB])
        )
        await transport.sendVideoFrame(frame)
        try await transport.sendSwitchMode(mode: .mirror, width: 1920, height: 1200, fps: 60)
        try await transport.sendSetAudio(enabled: false)

        // Receiver triggers FORCE_IDR and PREEMPTED
        try await Task.sleep(for: .milliseconds(80))
        receiver.sendForceIdr()
        receiver.sendPreempted(by: "Bob's MacBook")
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(receiver.receivedControlTypes.contains("HELLO"))
        XCTAssertTrue(receiver.receivedControlTypes.contains("AUTH"))
        XCTAssertTrue(receiver.receivedControlTypes.contains("SWITCH_MODE"))
        XCTAssertTrue(receiver.receivedControlTypes.contains("SET_AUDIO"))
        XCTAssertGreaterThanOrEqual(receiver.receivedVideoPackets.count, 1)
        XCTAssertEqual(receiver.receivedVideoPackets.first?.header.frameID, 7)

        XCTAssertTrue(recorder.all.contains(.forceKeyFrameRequested))
        XCTAssertTrue(recorder.all.contains(.preempted(byClientName: "Bob's MacBook")))

        // Verify RESUME_SESSION over fresh connection
        let resume = try await transport.resumeSession(
            device: device,
            sessionID: welcome.sessionID,
            sessionToken: welcome.sessionToken
        )
        XCTAssertEqual(resume.udpMediaPort, receiver.udpPort)

        await transport.disconnect(reason: .userDisconnect)
    }

    func testTcpMediaFallbackStreamsFramesOverChannel1() async throws {
        let receiver = try LocalLoopbackReceiver(requiredPin: nil)
        defer { receiver.stop() }

        let transport = SwiftCastTransport(forceTcpMediaFallback: true)
        let device = DiscoveredDevice(
            id: "qs-tcp",
            roomName: "Firewall TV",
            host: "127.0.0.1",
            port: receiver.tcpPort
        )
        let req = CastHandshakeRequest(
            clientID: "mac-fw",
            clientName: "Mac Firewall",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        let outcome = try await transport.connect(device: device, request: req) { _ in }
        guard case .welcome = outcome else {
            return XCTFail("Expected welcome, got \(outcome)")
        }

        let frame = EncodedVideoFrame(
            frameID: 99,
            ptsMs: 500,
            isKeyFrame: true,
            codec: .h264,
            annexBData: Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x99])
        )
        await transport.sendVideoFrame(frame)
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(receiver.receivedTcpFallbackPackets.count, 1)
        XCTAssertEqual(receiver.receivedTcpFallbackPackets.first?.header.frameID, 99)
        await transport.disconnect(reason: .userDisconnect)
    }
}
