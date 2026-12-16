import Foundation
import Network
import QuickScreenKit
import Security

public final class SwiftCastTransport: CastTransporting, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.quickscreen.transport.swift", qos: .userInteractive)
    private let lock = NSLock()

    private var tcpConnection: NWConnection?
    private var udpConnection: NWConnection?
    private var decoder = WireFrameStreamDecoder()
    private var eventHandler: (@Sendable (TransportEvent) -> Void)?
    private var pendingResponseContinuation: CheckedContinuation<[String: Any], Error>?
    private var pendingNonce: String?
    private var activeDevice: DiscoveredDevice?
    private var seqNum: UInt16 = 0
    private var useTcpMediaFallback = false
    private let useTLS: Bool
    private var isIntentionalDisconnect = false
    private var retransmitRing: [UInt16: Data] = [:]
    private var retransmitOrder: [UInt16] = []

    public init(forceTcpMediaFallback: Bool = false, useTLS: Bool = false) {
        self.useTcpMediaFallback = forceTcpMediaFallback
        self.useTLS = useTLS
    }

    public func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome {
        await closeSockets(intentional: true)

        lock.withLock {
            self.eventHandler = eventHandler
            self.activeDevice = device
            self.isIntentionalDisconnect = false
            self.decoder = WireFrameStreamDecoder()
            self.pendingNonce = nil
        }

        let tcpConn = try await openTcpConnection(host: device.host, port: device.port)
        lock.withLock { self.tcpConnection = tcpConn }
        startReceiveLoop(on: tcpConn)

        let helloPayload: [String: Any] = [
            "type": "HELLO",
            "protocol_version": 1,
            "client_id": request.clientID,
            "client_name": request.clientName,
            "platform": "macos",
            "supported_codecs": request.supportedCodecs.map(\.rawValue),
            "desired_mode": request.desiredMode.rawValue,
            "width": request.width,
            "height": request.height,
            "fps": request.fps,
            "audio_enabled": request.audioEnabled
        ]

        let response = try await sendControlAndAwaitResponse(helloPayload)
        let type = response["type"] as? String ?? ""

        switch type {
        case "WELCOME":
            let welcome = try parseWelcome(response)
            try await setupMediaChannel(host: device.host, udpPort: welcome.udpMediaPort)
            return .welcome(welcome)
        case "CHALLENGE":
            let nonce = response["nonce"] as? String ?? ""
            lock.withLock { self.pendingNonce = nonce }
            return .pinChallenge(nonce: nonce)
        case "REJECT":
            let code = response["code"] as? String ?? "REJECTED"
            let currentCaster = response["current_caster"] as? String
            await closeSockets(intentional: true)
            return .rejected(code: code, currentCaster: currentCaster)
        default:
            throw TransportError.protocolError("Unexpected handshake reply: \(type)")
        }
    }

    public func submitPin(_ pin: String) async throws -> SessionWelcome {
        let (nonce, device) = lock.withLock { (pendingNonce, activeDevice) }
        guard let nonce, let device else {
            throw TransportError.protocolError("No pending PIN challenge")
        }

        let hmac = PinAuth.computeHmacHex(nonce: nonce, pin: pin)
        let response = try await sendControlAndAwaitResponse([
            "type": "AUTH",
            "pin_hmac": hmac
        ])

        let type = response["type"] as? String ?? ""
        switch type {
        case "WELCOME":
            let welcome = try parseWelcome(response)
            try await setupMediaChannel(host: device.host, udpPort: welcome.udpMediaPort)
            return welcome
        case "REJECT":
            let code = response["code"] as? String ?? "INVALID_PIN"
            if code == "BUSY_LOCKED" {
                throw TransportError.busyLocked(currentCaster: response["current_caster"] as? String)
            }
            throw TransportError.invalidPin
        default:
            throw TransportError.protocolError("Unexpected AUTH reply: \(type)")
        }
    }

    public func resumeSession(
        device: DiscoveredDevice,
        sessionID: String,
        sessionToken: String
    ) async throws -> SessionResumeOK {
        await closeSockets(intentional: true)

        lock.withLock {
            self.activeDevice = device
            self.isIntentionalDisconnect = false
            self.decoder = WireFrameStreamDecoder()
        }

        let tcpConn = try await openTcpConnection(host: device.host, port: device.port)
        lock.withLock { self.tcpConnection = tcpConn }
        startReceiveLoop(on: tcpConn)

        let response = try await sendControlAndAwaitResponse([
            "type": "RESUME_SESSION",
            "session_id": sessionID,
            "session_token": sessionToken
        ])

        guard (response["type"] as? String) == "RESUME_OK" else {
            throw TransportError.connectionLost
        }

        let udpPortInt = (response["udp_port"] as? Int)
            ?? (response["udp_media_port"] as? Int)
            ?? Int(QuickScreenDefaults.mediaUDPPort)
        let udpPort = UInt16(clamping: udpPortInt)
        try await setupMediaChannel(host: device.host, udpPort: udpPort)
        return SessionResumeOK(udpMediaPort: udpPort)
    }

    public func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {
        try await sendControlJSON([
            "type": "SWITCH_MODE",
            "mode": mode.rawValue,
            "width": width,
            "height": height,
            "fps": fps
        ])
    }

    public func sendSetAudio(enabled: Bool) async throws {
        try await sendControlJSON([
            "type": "SET_AUDIO",
            "enabled": enabled
        ])
    }

    public func sendVideoFrame(_ frame: EncodedVideoFrame) async {
        let packets: [Data] = lock.withLock {
            let pkts = MediaPacketCodec.packetizeVideoFrame(frame, nextSeqNum: &seqNum)
            for pkt in pkts {
                if pkt.count >= 6 {
                    let s = (UInt16(pkt[4]) << 8) | UInt16(pkt[5])
                    cacheForRetransmit(seq: s, packet: pkt)
                }
            }
            return pkts
        }
        for pkt in packets {
            sendMediaPacket(pkt)
        }
    }

    public func sendAudioPacket(_ packet: EncodedAudioPacket) async {
        let raw: Data = lock.withLock {
            MediaPacketCodec.packetizeAudio(packet, nextSeqNum: &seqNum)
        }
        sendMediaPacket(raw)
    }

    public func disconnect(reason: DisconnectReason) async {
        try? await sendControlJSON([
            "type": "BYE",
            "reason": reason.rawValue
        ])
        await closeSockets(intentional: true)
    }

    // MARK: - Internals

    private func cacheForRetransmit(seq: UInt16, packet: Data) {
        retransmitRing[seq] = packet
        retransmitOrder.append(seq)
        while retransmitOrder.count > 256 {
            let oldest = retransmitOrder.removeFirst()
            retransmitRing.removeValue(forKey: oldest)
        }
    }

    private func sendMediaPacket(_ rawPacket: Data) {
        let (fallback, udp, tcp) = lock.withLock { (useTcpMediaFallback, udpConnection, tcpConnection) }
        if !fallback, let udp {
            udp.send(content: rawPacket, completion: .contentProcessed { _ in })
        } else if let tcp {
            let framed = WireFrameCodec.encode(channel: .mediaFallback, payload: rawPacket)
            tcp.send(content: framed, completion: .contentProcessed { _ in })
        }
    }

    private func setupMediaChannel(host: String, udpPort: UInt16) async throws {
        let fallback = lock.withLock { useTcpMediaFallback }
        if fallback {
            let handler = lock.withLock { eventHandler }
            handler?(.transportModeChanged("tcp_fallback"))
            return
        }
        guard let nwPort = NWEndpoint.Port(rawValue: udpPort) else {
            throw TransportError.protocolError("Invalid UDP port \(udpPort)")
        }
        let udpConn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)
        udpConn.start(queue: queue)
        lock.withLock { self.udpConnection = udpConn }
        let handler = lock.withLock { eventHandler }
        handler?(.transportModeChanged("udp"))
    }

    private func openTcpConnection(host: String, port: UInt16) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw TransportError.connectionFailed("Invalid TCP port \(port)")
        }
        let parameters: NWParameters
        if useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv13)
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, "quickscreen.local")
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, verifyComplete in
                    // Self-signed LAN receiver cert (TOFU handled at application layer)
                    verifyComplete(true)
                },
                queue
            )
            parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.setIfUnset() {
                        continuation.resume()
                    }
                case .failed(let err):
                    if resumed.setIfUnset() {
                        continuation.resume(throwing: TransportError.connectionFailed(err.localizedDescription))
                    }
                case .cancelled:
                    if resumed.setIfUnset() {
                        continuation.resume(throwing: TransportError.connectionLost)
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.handleUnexpectedDrop()
            default:
                break
            }
        }
        return conn
    }

    private func sendControlJSON(_ dict: [String: Any]) async throws {
        guard let conn = lock.withLock({ tcpConnection }) else {
            throw TransportError.connectionLost
        }
        let jsonData = try JSONSerialization.data(withJSONObject: dict)
        let framed = WireFrameCodec.encode(channel: .control, payload: jsonData)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: TransportError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func sendControlAndAwaitResponse(_ dict: [String: Any]) async throws -> [String: Any] {
        try await sendControlJSON(dict)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            lock.withLock {
                self.pendingResponseContinuation = continuation
            }
        }
    }

    private func startReceiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let frames = try self.lock.withLock { try self.decoder.feed(data) }
                    for frame in frames where frame.channel == .control {
                        self.handleIncomingControl(frame.payload)
                    }
                } catch {
                    self.handleUnexpectedDrop()
                    return
                }
            }
            if isComplete || error != nil {
                self.handleUnexpectedDrop()
                return
            }
            self.startReceiveLoop(on: conn)
        }
    }

    private func handleIncomingControl(_ payload: Data) {
        guard let dict = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let type = dict["type"] as? String else {
            return
        }

        let pending = lock.withLock { () -> CheckedContinuation<[String: Any], Error>? in
            if ["WELCOME", "CHALLENGE", "REJECT", "RESUME_OK"].contains(type),
               let cont = pendingResponseContinuation {
                pendingResponseContinuation = nil
                return cont
            }
            return nil
        }

        if let pending {
            pending.resume(returning: dict)
            return
        }

        let handler = lock.withLock { eventHandler }
        switch type {
        case "FORCE_IDR":
            handler?(.forceKeyFrameRequested)
        case "BITRATE_HINT":
            if let kbps = dict["target_kbps"] as? Int {
                handler?(.bitrateHint(targetKbps: kbps))
            }
        case "PREEMPTED":
            let by = dict["by_client_name"] as? String ?? "其他设备"
            lock.withLock { isIntentionalDisconnect = true }
            handler?(.preempted(byClientName: by))
        case "BYE":
            let reason = dict["reason"] as? String ?? "force_disconnect"
            lock.withLock { isIntentionalDisconnect = true }
            handler?(.terminatedByHost(reason: reason))
        case "NACK":
            if let seqs = dict["seqs"] as? [Int] {
                for seqVal in seqs {
                    if let cached = lock.withLock({ retransmitRing[UInt16(truncatingIfNeeded: seqVal)] }) {
                        sendMediaPacket(cached)
                    }
                }
            }
        default:
            break
        }
    }

    private func handleUnexpectedDrop() {
        let (wasIntentional, pending, handler) = lock.withLock {
            () -> (Bool, CheckedContinuation<[String: Any], Error>?, (@Sendable (TransportEvent) -> Void)?) in
            let p = pendingResponseContinuation
            pendingResponseContinuation = nil
            return (isIntentionalDisconnect, p, eventHandler)
        }
        pending?.resume(throwing: TransportError.connectionLost)
        if !wasIntentional {
            handler?(.connectionDropped)
        }
    }

    private func closeSockets(intentional: Bool) async {
        let (tcp, udp, pending) = lock.withLock {
            () -> (NWConnection?, NWConnection?, CheckedContinuation<[String: Any], Error>?) in
            isIntentionalDisconnect = intentional
            let t = tcpConnection
            let u = udpConnection
            let p = pendingResponseContinuation
            tcpConnection = nil
            udpConnection = nil
            pendingResponseContinuation = nil
            retransmitRing.removeAll()
            retransmitOrder.removeAll()
            return (t, u, p)
        }
        pending?.resume(throwing: TransportError.connectionLost)
        tcp?.cancel()
        udp?.cancel()
    }

    private func parseWelcome(_ dict: [String: Any]) throws -> SessionWelcome {
        guard let sessionID = dict["session_id"] as? String,
              let sessionToken = dict["session_token"] as? String else {
            throw TransportError.protocolError("Missing session_id or session_token in WELCOME")
        }
        let codecStr = (dict["selected_codec"] as? String ?? "h264").lowercased()
        let codec = VideoCodec(rawValue: codecStr) ?? .h264
        let udpPortInt = dict["udp_media_port"] as? Int ?? Int(QuickScreenDefaults.mediaUDPPort)
        let bitrate = dict["initial_bitrate_kbps"] as? Int ?? 16_000
        let grace = dict["grace_period_sec"] as? Int ?? QuickScreenDefaults.reconnectGraceSeconds

        return SessionWelcome(
            sessionID: sessionID,
            sessionToken: sessionToken,
            selectedCodec: codec,
            udpMediaPort: UInt16(clamping: udpPortInt),
            initialBitrateKbps: bitrate,
            gracePeriodSeconds: grace
        )
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func setIfUnset() -> Bool {
        lock.withLock {
            if flag { return false }
            flag = true
            return true
        }
    }
}
