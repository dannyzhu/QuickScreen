internal import CQuickScreenCore
import Foundation
import QuickScreenKit

public enum CoreFFIError: Error, Sendable, Equatable, LocalizedError {
    case status(Int32)
    case receiverStartFailed
    case senderConnectFailed
    case senderResumeFailed

    public var errorDescription: String? {
        switch self {
        case .status(let code):
            return "quickscreen-core FFI returned error code \(code)"
        case .receiverStartFailed:
            return "Failed to start Rust quickscreen-core receiver"
        case .senderConnectFailed:
            return "Failed to connect Rust quickscreen-core sender"
        case .senderResumeFailed:
            return "Failed to resume Rust quickscreen-core session"
        }
    }
}

public struct ReceivedMediaFrame: Sendable, Equatable {
    public let packetType: UInt8
    public let isKeyFrame: Bool
    public let isCodecConfig: Bool
    public let frameID: UInt32
    public let ptsMs: UInt32
    public let data: Data
}

/// Swift wrapper around Rust `quickscreen-core` C-ABI (`quickscreen_core.h`).
public enum QuickScreenCoreFFI {
    public static func encodeQuickCode(host: String, port: UInt16 = QuickScreenDefaults.controlPort) throws -> String {
        var buffer = [CChar](repeating: 0, count: 16)
        let status = host.withCString { cHost in
            qs_quick_code_encode(cHost, port, &buffer, buffer.count)
        }
        guard status == QS_OK else {
            throw CoreFFIError.status(status)
        }
        return stringFromCBuffer(buffer)
    }

    public static func decodeQuickCode(_ code: String) throws -> ResolvedEndpoint {
        var ipBuf = [CChar](repeating: 0, count: 64)
        var port: UInt16 = 0
        let status = code.withCString { cCode in
            qs_quick_code_decode(cCode, &ipBuf, ipBuf.count, &port)
        }
        guard status == QS_OK else {
            throw CoreFFIError.status(status)
        }
        return ResolvedEndpoint(host: stringFromCBuffer(ipBuf), port: port, source: .quickCode)
    }

    public static func parseConnectTarget(_ input: String) throws -> ResolvedEndpoint {
        var ipBuf = [CChar](repeating: 0, count: 64)
        var port: UInt16 = 0
        let status = input.withCString { cInput in
            qs_parse_connect_target(cInput, &ipBuf, ipBuf.count, &port)
        }
        guard status == QS_OK else {
            throw CoreFFIError.status(status)
        }
        return ResolvedEndpoint(host: stringFromCBuffer(ipBuf), port: port, source: .directAddress)
    }

    public static func computePinHmac(nonce: String, pin: String) throws -> String {
        var hexBuf = [CChar](repeating: 0, count: 128)
        let status = nonce.withCString { cNonce in
            pin.withCString { cPin in
                qs_compute_pin_hmac(cNonce, cPin, &hexBuf, hexBuf.count)
            }
        }
        guard status == QS_OK else {
            throw CoreFFIError.status(status)
        }
        return stringFromCBuffer(hexBuf)
    }

    public static func verifyPinHmac(nonce: String, pin: String, providedHex: String) -> Bool {
        let status = nonce.withCString { cNonce in
            pin.withCString { cPin in
                providedHex.withCString { cHex in
                    qs_verify_pin_hmac(cNonce, cPin, cHex)
                }
            }
        }
        return status == 1
    }

    fileprivate static func stringFromCBuffer(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    fileprivate static func stringFromFixedCArray<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix(while: { $0 != 0 })
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}

public typealias RustCoreLoopbackReceiver = RustDirectReceiver

/// A live receiver owns one TLS identity, listener and event stream.
public final class RustDirectReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    public let tcpPort: UInt16
    public let udpPort: UInt16

    public init(
        bindIP: String = "127.0.0.1",
        tcpPort: UInt16 = 0,
        udpPort: UInt16 = 0,
        pin: String? = nil,
        preemptionPolicy: PreemptionPolicy = .lastWins,
        identityDirectory: URL? = nil
    ) throws {
        var boundTcp: UInt16 = 0
        var boundUdp: UInt16 = 0
        let policyByte: UInt8 = (preemptionPolicy == .firstLocked)
            ? UInt8(QS_PREEMPT_FIRST_LOCKED)
            : UInt8(QS_PREEMPT_LAST_WINS)

        if let directory = identityDirectory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        let cert = identityDirectory?.appendingPathComponent("cert.pem").path
        let key = identityDirectory?.appendingPathComponent("key.pem").path
        let rawHandle = qs_receiver_start_with_tls(bindIP, tcpPort, udpPort, pin, policyByte,
                                                    cert, key, &boundTcp, &boundUdp)
        guard let rawHandle else {
            throw CoreFFIError.receiverStartFailed
        }
        self.handle = rawHandle
        self.tcpPort = boundTcp
        self.udpPort = boundUdp
    }

    public var certSha256: String? {
        guard let h = lock.withLock({ handle }) else { return nil }
        var buf = [CChar](repeating: 0, count: 96)
        let status = qs_receiver_get_cert_sha256(h, &buf, buf.count)
        guard status == QS_OK else { return nil }
        let value = QuickScreenCoreFFI.stringFromCBuffer(buf)
        return value.isEmpty ? nil : value
    }

    public func attachDiagnosticDecoder() {
        guard let h = lock.withLock({ handle }) else { return }
        _ = qs_receiver_attach_diagnostic_decoder(h)
    }

    public func pollDiagnosticFrame() -> (Int, UInt64, Data) {
        guard let h = lock.withLock({ handle }) else { return (-1, 0, Data()) }
        var run: UInt64 = 0
        var bytes = Data(count: 1 << 20)
        let n = bytes.withUnsafeMutableBytes { buffer in
            qs_receiver_poll_diagnostic_frame(h, &run, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
        return (Int(n), run, n > 0 ? bytes.prefix(Int(n)) : Data())
    }

    public func reportDiagnosticDecode(id: UInt64, frames: UInt32, us: UInt64, hardware: Bool?) {
        guard let h = lock.withLock({ handle }) else { return }
        _ = qs_receiver_report_diagnostic_decode(h, id, frames, us, hardware.map { $0 ? 1 : 0 } ?? -1)
    }

    public func setDiagnostics(id: String, allowed: Bool) {
        guard let h = lock.withLock({ handle }) else { return }
        _ = qs_receiver_set_diagnostic_id(h, id)
        _ = qs_receiver_enable_diagnostics(h, allowed ? 1 : 0)
    }

    /// Media sockets are restricted to the live Direct debug overlay. Do not
    /// decode client names, session IDs or control-plane addresses here.
    public struct LinkStats: Decodable {
        public let transport, encoder: String
        public let rtt_ms, rtt_jitter_ms: Double?
        public let nack_sent_packets, force_idr_count, rx_packets: UInt64
        public let video_sender, video_receiver, audio_sender, audio_receiver: String?
        public let video_quality, video_bitrate_mode: String?
        public let video_target_kbps, video_limit_kbps, video_fps: UInt32?
        public let rx_video_bytes: UInt64?
        public let audio_transport, audio_codec: String?
        public let audio_sample_rate, audio_target_kbps: UInt32?
        public let rx_audio_wire_bytes, rx_audio_wire_frames: UInt64?
        public let audio_decode_errors, audio_decode_us, audio_gaps: UInt64?
        public let rx_audio_late, rx_audio_reordered, rx_audio_plc: UInt64?
        public let audio_jitter_us, audio_jitter_buffer_ms: UInt64?
    }

    /// Publishes only the current target and permitted alternatives over Direct TLS.
    @discardableResult
    public func setDisplayStateJSON(_ data: Data) -> Bool {
        guard let h = lock.withLock({ handle }), data.count <= 16_384,
              !data.contains(0), let json = String(data: data, encoding: .utf8) else { return false }
        return qs_receiver_set_display_state(h, json) == QS_OK
    }

    public func linkStats() -> LinkStats? {
        guard let h = lock.withLock({ handle }) else { return nil }
        var buf = [CChar](repeating: 0, count: 8192)
        guard qs_receiver_get_stats_json(h, &buf, buf.count) == 1 else { return nil }
        let data = buf.withUnsafeBytes { Data($0.prefix { $0 != 0 }) }
        return try? JSONDecoder().decode(LinkStats.self, from: data)
    }

    public func pollEventJSON(timeoutMs: UInt32 = 1000) -> String? {
        guard let h = lock.withLock({ handle }) else { return nil }
        var buf = [CChar](repeating: 0, count: 2048)
        let status = qs_receiver_poll_event(h, timeoutMs, &buf, buf.count)
        guard status == 1 else { return nil }
        return QuickScreenCoreFFI.stringFromCBuffer(buf)
    }

    public func forceDisconnect() {
        guard let h = lock.withLock({ handle }) else { return }
        _ = qs_receiver_force_disconnect(h)
    }

    public func preemptActive(byClientName: String) {
        guard let h = lock.withLock({ handle }) else { return }
        byClientName.withCString { cName in
            _ = qs_receiver_preempt_active(h, cName)
        }
    }

    public func setExternalBusy(_ casterName: String?) {
        guard let h = lock.withLock({ handle }) else { return }
        if let casterName {
            casterName.withCString { cName in
                _ = qs_receiver_set_external_busy(h, cName)
            }
        } else {
            _ = qs_receiver_set_external_busy(h, nil)
        }
    }

    public func requestKeyFrame() {
        guard let h = lock.withLock({ handle }) else { return }
        _ = qs_receiver_request_keyframe(h)
    }

    public func updatePolicy(pin: String?, preemptionPolicy: PreemptionPolicy) {
        guard let h = lock.withLock({ handle }) else { return }
        let policyByte: UInt8 = (preemptionPolicy == .firstLocked)
            ? UInt8(QS_PREEMPT_FIRST_LOCKED)
            : UInt8(QS_PREEMPT_LAST_WINS)
        if let pin {
            pin.withCString { cPin in
                _ = qs_receiver_update_policy(h, cPin, policyByte)
            }
        } else {
            _ = qs_receiver_update_policy(h, nil, policyByte)
        }
    }

    @discardableResult
    public func setSupportedCodecs(_ codecs: [VideoCodec]) -> Bool {
        guard let h = lock.withLock({ handle }) else { return false }
        let csv = codecs.map(\.rawValue).joined(separator: ",")
        guard !csv.isEmpty else { return false }
        let status = csv.withCString { cCsv in
            qs_receiver_set_supported_codecs(h, cCsv)
        }
        return status == QS_OK
    }

    public func pollVideoFrame(timeoutMs: UInt32 = 1000) -> ReceivedMediaFrame? {
        guard let h = lock.withLock({ handle }) else { return nil }
        var frame = QsMediaFrame()
        let status = qs_receiver_poll_video_frame(h, timeoutMs, &frame)
        guard status == 1 else { return nil }
        defer {
            if frame.data != nil && frame.data_len > 0 {
                qs_bytes_free(frame.data, frame.data_len)
            }
        }
        let payload = (frame.data != nil && frame.data_len > 0)
            ? Data(bytes: frame.data, count: frame.data_len)
            : Data()
        return ReceivedMediaFrame(
            packetType: frame.pkt_type,
            isKeyFrame: frame.is_keyframe != 0,
            isCodecConfig: frame.is_codec_config != 0,
            frameID: frame.frame_id,
            ptsMs: frame.pts_ms,
            data: payload
        )
    }

    public func pollAudioFrame(timeoutMs: UInt32 = 1000) -> ReceivedMediaFrame? {
        guard let h = lock.withLock({ handle }) else { return nil }
        var frame = QsMediaFrame()
        let status = qs_receiver_poll_audio_frame(h, timeoutMs, &frame)
        guard status == 1 else { return nil }
        defer {
            if frame.data != nil && frame.data_len > 0 {
                qs_bytes_free(frame.data, frame.data_len)
            }
        }
        let payload = (frame.data != nil && frame.data_len > 0)
            ? Data(bytes: frame.data, count: frame.data_len)
            : Data()
        return ReceivedMediaFrame(
            packetType: frame.pkt_type,
            isKeyFrame: frame.is_keyframe != 0,
            isCodecConfig: frame.is_codec_config != 0,
            frameID: frame.frame_id,
            ptsMs: frame.pts_ms,
            data: payload
        )
    }

    public func stop() {
        let h = lock.withLock { () -> OpaquePointer? in
            let current = handle
            handle = nil
            return current
        }
        if let h {
            qs_receiver_stop(h)
        }
    }

    deinit {
        stop()
    }
}

/// Production `CastTransporting` implementation backed directly by Rust `quickscreen-core` FFI
/// (TLS 1.3 control channel with TOFU cert pinning, HMAC-authenticated UDP media binding,
/// structured error codes, and asynchronous `qs_sender_poll_event` delivery).
public final class RustCoreCastTransport: CastTransporting, @unchecked Sendable {
    private let condition = NSCondition()
    private let ffiQueue = DispatchQueue(label: "com.quickscreen.ffi.sender.io", qos: .userInitiated, attributes: .concurrent)

    private var senderHandle: OpaquePointer?
    private var activeGeneration: UInt64 = 0
    private var connectEpoch: UInt64 = 0
    private var inFlightSendOrControlCalls: Int = 0
    private var isTearingDown = false
    private var wasIntentionalOrPreempted = false
    private var dropNotifiedForGeneration: UInt64 = 0
    private var pollerWorkItem: DispatchWorkItem?

    private var pendingDevice: DiscoveredDevice?
    private var pendingRequest: CastHandshakeRequest?
    private var eventHandler: (@Sendable (TransportEvent) -> Void)?
    private var ephemeralPinnedCerts: [String: String] = [:]
    private let certStore: TrustedDeviceCertStore?
    private let forceTcpFallback: Bool
    private var audioFrameCounter: UInt32 = 0

    public init(
        forceTcpFallback: Bool = false,
        certStore: TrustedDeviceCertStore? = nil
    ) {
        self.forceTcpFallback = forceTcpFallback
        self.certStore = certStore
    }

    public func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome {
        await disconnect(reason: .userDisconnect)

        let attemptEpoch = condition.withLock { () -> UInt64 in
            self.connectEpoch &+= 1
            self.pendingDevice = device
            self.pendingRequest = request
            self.eventHandler = eventHandler
            self.wasIntentionalOrPreempted = false
            self.isTearingDown = false
            return self.connectEpoch
        }

        return try await performConnectEx(device: device, request: request, pin: nil, attemptEpoch: attemptEpoch)
    }

    public func submitPin(_ pin: String) async throws -> SessionWelcome {
        let (device, request, attemptEpoch) = condition.withLock { () -> (DiscoveredDevice?, CastHandshakeRequest?, UInt64) in
            guard let dev = pendingDevice, let req = pendingRequest else {
                return (nil, nil, 0)
            }
            self.connectEpoch &+= 1
            return (dev, req, self.connectEpoch)
        }

        guard let device, let request else {
            throw TransportError.protocolError("No pending device for PIN authentication")
        }

        let outcome = try await performConnectEx(device: device, request: request, pin: pin, attemptEpoch: attemptEpoch)
        switch outcome {
        case .welcome(let welcome):
            return welcome
        case .pinChallenge:
            throw TransportError.invalidPin
        case .rejected(let code, let currentCaster):
            if code == "BUSY_LOCKED" {
                throw TransportError.busyLocked(currentCaster: currentCaster)
            }
            throw TransportError.invalidPin
        }
    }

    public func resumeSession(
        device: DiscoveredDevice,
        sessionID: String,
        sessionToken: String
    ) async throws -> SessionResumeOK {
        let attemptEpoch = condition.withLock { () -> UInt64 in
            self.connectEpoch &+= 1
            return self.connectEpoch
        }
        let expectedCert = expectedCertFingerprint(for: device)
        let fallbackFlag: UInt8 = forceTcpFallback ? 1 : 0

        let (rawHandle, result): (OpaquePointer?, QsConnectResult) = await withCheckedContinuation { continuation in
            ffiQueue.async {
                var outResult = QsConnectResult()
                let resumed: OpaquePointer? = device.host.withCString { cHost in
                    sessionID.withCString { cSess in
                        sessionToken.withCString { cTok in
                            if let expectedCert {
                                return expectedCert.withCString { cCert in
                                    qs_sender_resume_ex(cHost, device.port, cSess, cTok, fallbackFlag, cCert, 2500, &outResult)
                                }
                            } else {
                                return qs_sender_resume_ex(cHost, device.port, cSess, cTok, fallbackFlag, nil, 2500, &outResult)
                            }
                        }
                    }
                }
                continuation.resume(returning: (resumed, outResult))
            }
        }

        // R2: Reject stale resume if disconnect/sleep/new connect occurred while awaiting FFI
        let isStale = condition.withLock { self.connectEpoch != attemptEpoch }
        if isStale {
            if let rawSender = rawHandle {
                qs_sender_disconnect(rawSender)
            }
            throw CancellationError()
        }

        if result.status == QS_ERR_TLS_UNTRUSTED {
            let actual = QuickScreenCoreFFI.stringFromFixedCArray(result.server_cert_sha256)
            throw TransportError.untrustedDeviceIdentity(
                deviceID: device.id,
                expectedFingerprint: expectedCert ?? "",
                actualFingerprint: actual
            )
        }

        guard result.status == QS_OK, let resumed = rawHandle else {
            throw TransportError.connectionLost
        }

        let serverCert = QuickScreenCoreFFI.stringFromFixedCArray(result.server_cert_sha256)
        if !serverCert.isEmpty, let store = certStore {
            if case .mismatch(let expected, let actual) = store.verifyOrTrust(deviceID: device.id, host: device.host, fingerprint: serverCert) {
                qs_sender_disconnect(resumed)
                throw TransportError.untrustedDeviceIdentity(
                    deviceID: device.id,
                    expectedFingerprint: expected,
                    actualFingerprint: actual
                )
            }
        }

        try installActiveHandle(
            resumed,
            device: device,
            serverCert: serverCert,
            dropPreviousAbruptly: true,
            expectedEpoch: attemptEpoch
        )

        let modeLabel = (result.transport_mode == UInt32(QS_TRANSPORT_TCP_FALLBACK)) ? "tcp_fallback" : "udp"
        let handler = currentEventHandler()
        handler?(.transportModeChanged(modeLabel))
        let udpPort = result.udp_media_port > 0 ? result.udp_media_port : QuickScreenDefaults.mediaUDPPort
        return SessionResumeOK(udpMediaPort: udpPort)
    }

    public func displayStateJSON() -> Data? {
        var bytes = [CChar](repeating: 0, count: 16_384)
        guard withActiveHandle({ qs_sender_display_state_json($0, &bytes, bytes.count) }) == 1 else {
            return nil
        }
        return bytes.withUnsafeBytes { Data($0.prefix { $0 != 0 }) }
    }

    public func selectDisplay(id: String) async throws {
        guard !id.utf8.contains(0) else { throw CoreFFIError.status(Int32(QS_ERR_INVALID_INPUT)) }
        try Task.checkCancellation()
        guard let status = withActiveHandle({ qs_sender_select_display($0, id) }) else {
            throw TransportError.connectionLost
        }
        guard status == QS_OK else { throw CoreFFIError.status(status) }
    }

    public func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {
        guard let status = withActiveHandle({ h in
            mode.rawValue.withCString { cMode in
                qs_sender_switch_mode(h, cMode, UInt32(width), UInt32(height), UInt32(fps))
            }
        }) else {
            throw TransportError.connectionLost
        }
        guard status == QS_OK else {
            handlePotentialLinkDropStatus(status)
            throw CoreFFIError.status(status)
        }
    }

    public func sendVideoProfile(_ profile: DirectVideoProfile) async {
        // Optional diagnostics. An unsupported or failed report never changes
        // the casting state, and a cancelled capture cannot report to a new peer.
        _ = withActiveHandle { handle in
            guard !Task.isCancelled else { return Int32(QS_OK) }
            return qs_sender_set_video_profile(handle, profile.quality, profile.bitrateMode,
                                               profile.targetKbps, profile.fps)
        }
    }

    public func sendAudioQuality(_ quality: DirectAudioQuality) async throws {
        guard let status = withActiveHandle({ handle in
            qs_sender_set_audio_quality(handle, quality.rawValue)
        }) else {
            throw TransportError.connectionLost
        }
        guard status == QS_OK else { throw CoreFFIError.status(status) }
    }

    public func sendSetAudio(enabled: Bool) async throws {
        guard let status = withActiveHandle({ h in
            qs_sender_set_audio(h, enabled ? 1 : 0)
        }) else {
            throw TransportError.connectionLost
        }
        guard status == QS_OK else {
            handlePotentialLinkDropStatus(status)
            throw CoreFFIError.status(status)
        }
    }

    public func sendVideoFrame(_ frame: EncodedVideoFrame) async {
        guard let status = withActiveHandle({ h in
            guard !Task.isCancelled else { return Int32(QS_OK) }
            return frame.annexBData.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return Int32(QS_OK)
                }
                let t = frame.timing
                var timing = QsFrameProfile()
                timing.width = t.width
                timing.height = t.height
                timing.fps = t.fps
                timing.codec = frame.codec == .h264 ? 264 : 265
                timing.prepare_us = t.prepareUs
                timing.encode_us = t.encodeUs
                timing.capture_us = t.captureUs
                timing.scale_us = t.scaleUs
                timing.pipeline_wait_us = t.pipelineWaitUs
                timing.pipeline_skips = t.pipelineSkips
                timing.target_kbps = t.targetKbps
                timing.burst_bytes = t.burstBytes
                timing.queue_drops = t.queueDrops
                if t.encodedNs != 0 {
                    let now = DispatchTime.now().uptimeNanoseconds
                    timing.queue_us = (now - min(now, t.encodedNs)) / 1000
                }
                let profile = QsFrameProfileV2(base: timing, gop_frames: t.gopFrames, min_qp: t.minQP,
                                              controls_requested: t.controlsRequested,
                                              controls_accepted: t.controlsAccepted,
                                              controls_verified: t.controlsVerified)
                return qs_sender_send_video_profiled_v4(
                    h,
                    frame.frameID,
                    frame.ptsMs,
                    frame.isKeyFrame ? 1 : 0,
                    frame.isCodecConfig ? 1 : 0,
                    frame.encoder.rawValue,
                    profile, t.refreshRequest, t.fixedFPS, t.schedulerLateUs, t.replacedInputs,
                    ptr,
                    raw.count
                )
            }
        }) else {
            return
        }
        handlePotentialLinkDropStatus(status)
    }

    public func sendAudioPacket(_ packet: EncodedAudioPacket) async {
        let frameID = condition.withLock { () -> UInt32 in
            let id = audioFrameCounter
            audioFrameCounter &+= 1
            return id
        }

        guard let status = withActiveHandle({ h in
            guard !Task.isCancelled else { return Int32(QS_OK) }
            return packet.payload.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return Int32(QS_OK)
                }
                return qs_sender_send_audio(h, frameID, packet.ptsMs, ptr, raw.count)
            }
        }) else {
            return
        }
        handlePotentialLinkDropStatus(status)
    }

    public func pingRttMicroseconds() throws -> UInt64 {
        var rttUs: UInt64 = 0
        guard let status = withActiveHandle({ h in
            qs_sender_ping(h, &rttUs)
        }) else {
            throw TransportError.connectionLost
        }
        guard status == QS_OK else {
            handlePotentialLinkDropStatus(status)
            throw CoreFFIError.status(status)
        }
        let handler = currentEventHandler()
        handler?(.rttUpdated(rttMs: Double(rttUs) / 1000.0))
        return rttUs
    }

    public func simulateAbruptDrop() {
        teardownActiveHandle(abrupt: true, markIntentional: false)
    }

    public func disconnect(reason: DisconnectReason) async {
        condition.withLock {
            connectEpoch &+= 1
            pendingDevice = nil
            pendingRequest = nil
        }
        teardownActiveHandle(abrupt: false, markIntentional: true)
    }

    deinit {
        condition.withLock {
            connectEpoch &+= 1
        }
        teardownActiveHandle(abrupt: false, markIntentional: true)
    }

    // MARK: - Private Connect & Handle Lifecycle (S7 Race-Free)

    private func performConnectEx(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        pin: String?,
        attemptEpoch: UInt64
    ) async throws -> HandshakeOutcome {
        let expectedCert = expectedCertFingerprint(for: device)
        let codecsCsv = request.supportedCodecs.map(\.rawValue).joined(separator: ",")
        let fallbackFlag: UInt8 = forceTcpFallback ? 1 : 0

        let (rawHandle, result): (OpaquePointer?, QsConnectResult) = await withCheckedContinuation { continuation in
            ffiQueue.async {
                var outResult = QsConnectResult()
                let handle: OpaquePointer? = device.host.withCString { cHost in
                    request.clientID.withCString { cClientID in
                        request.clientName.withCString { cClientName in
                            request.desiredMode.rawValue.withCString { cMode in
                                codecsCsv.withCString { cCodecs in
                                    Self.withOptionalCString(pin) { cPin in
                                        Self.withOptionalCString(expectedCert) { cExpectedCert in
                                            var params = QsSenderConnectParams(
                                                host_ip: cHost,
                                                tcp_port: device.port,
                                                _pad0: 0,
                                                client_id: cClientID,
                                                client_name: cClientName,
                                                desired_mode: cMode,
                                                width: UInt32(request.width),
                                                height: UInt32(request.height),
                                                fps: UInt32(request.fps),
                                                audio_enabled: request.audioEnabled ? 1 : 0,
                                                force_tcp_fallback: fallbackFlag,
                                                _pad1: 0,
                                                supported_codecs_csv: cCodecs,
                                                pin_or_null: cPin,
                                                expected_cert_sha256_or_null: cExpectedCert,
                                                connect_timeout_ms: 5000
                                            )
                                            return qs_sender_connect_ex(&params, &outResult)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                continuation.resume(returning: (handle, outResult))
            }
        }

        // R2: Reject stale connect if disconnect/sleep/new connect occurred while awaiting FFI
        let isStale = condition.withLock { self.connectEpoch != attemptEpoch }
        if isStale {
            if let rawSender = rawHandle {
                qs_sender_disconnect(rawSender)
            }
            throw CancellationError()
        }

        switch result.status {
        case QS_OK:
            guard let rawSender = rawHandle else {
                throw CoreFFIError.senderConnectFailed
            }
            let serverCert = QuickScreenCoreFFI.stringFromFixedCArray(result.server_cert_sha256)
            if !serverCert.isEmpty, let store = certStore {
                if case .mismatch(let expected, let actual) = store.verifyOrTrust(deviceID: device.id, host: device.host, fingerprint: serverCert) {
                    qs_sender_disconnect(rawSender)
                    throw TransportError.untrustedDeviceIdentity(
                        deviceID: device.id,
                        expectedFingerprint: expected,
                        actualFingerprint: actual
                    )
                }
            }

            let sessionID = QuickScreenCoreFFI.stringFromFixedCArray(result.session_id)
            let sessionToken = QuickScreenCoreFFI.stringFromFixedCArray(result.session_token)
            let codecRaw = QuickScreenCoreFFI.stringFromFixedCArray(result.selected_codec).lowercased()
            let negotiatedCodec = VideoCodec(rawValue: codecRaw) ?? .h264
            let udpPort = result.udp_media_port > 0 ? result.udp_media_port : QuickScreenDefaults.mediaUDPPort
            let bitrate = result.initial_bitrate_kbps > 0 ? Int(result.initial_bitrate_kbps) : 16_000
            let graceSec = result.grace_period_sec > 0 ? Int(result.grace_period_sec) : QuickScreenDefaults.reconnectGraceSeconds

            try installActiveHandle(
                rawSender,
                device: device,
                serverCert: serverCert,
                dropPreviousAbruptly: false,
                expectedEpoch: attemptEpoch
            )

            let modeLabel = (result.transport_mode == UInt32(QS_TRANSPORT_TCP_FALLBACK)) ? "tcp_fallback" : "udp"
            let handler = currentEventHandler()
            handler?(.transportModeChanged(modeLabel))

            return .welcome(SessionWelcome(
                sessionID: sessionID.isEmpty ? "sess-rust" : sessionID,
                sessionToken: sessionToken,
                selectedCodec: negotiatedCodec,
                udpMediaPort: udpPort,
                initialBitrateKbps: bitrate,
                gracePeriodSeconds: graceSec
            ))

        case QS_ERR_PIN_REQUIRED:
            let nonce = QuickScreenCoreFFI.stringFromFixedCArray(result.challenge_nonce)
            return .pinChallenge(nonce: nonce.isEmpty ? "pin-challenge" : nonce)

        case QS_ERR_INVALID_PIN:
            throw TransportError.invalidPin

        case QS_ERR_BUSY_LOCKED:
            let caster = QuickScreenCoreFFI.stringFromFixedCArray(result.current_caster)
            return .rejected(code: "BUSY_LOCKED", currentCaster: caster.isEmpty ? nil : caster)

        case QS_ERR_TLS_UNTRUSTED:
            let actual = QuickScreenCoreFFI.stringFromFixedCArray(result.server_cert_sha256)
            throw TransportError.untrustedDeviceIdentity(
                deviceID: device.id,
                expectedFingerprint: expectedCert ?? "",
                actualFingerprint: actual
            )

        case QS_ERR_TIMEOUT:
            throw TransportError.connectionFailed("连接超时，请确认电视在线且局域网可达")

        case QS_ERR_IO:
            throw TransportError.connectionFailed("无法建立 TCP/TLS 连接，请检查网络或地址")

        default:
            throw TransportError.connectionFailed("连接失败（错误码 \(result.status)）")
        }
    }

    private func installActiveHandle(
        _ newHandle: OpaquePointer,
        device: DiscoveredDevice,
        serverCert: String,
        dropPreviousAbruptly: Bool,
        expectedEpoch: UInt64
    ) throws {
        condition.lock()
        guard connectEpoch == expectedEpoch else {
            condition.unlock()
            qs_sender_disconnect(newHandle)
            throw CancellationError()
        }
        let oldHandle = senderHandle
        let oldPoller = pollerWorkItem
        senderHandle = nil
        pollerWorkItem = nil
        isTearingDown = true
        while inFlightSendOrControlCalls > 0 {
            condition.wait()
        }
        guard connectEpoch == expectedEpoch else {
            isTearingDown = false
            condition.unlock()
            oldPoller?.cancel()
            if let oldHandle {
                if dropPreviousAbruptly {
                    qs_sender_drop_abruptly(oldHandle)
                } else {
                    qs_sender_disconnect(oldHandle)
                }
            }
            qs_sender_disconnect(newHandle)
            throw CancellationError()
        }
        activeGeneration &+= 1
        let gen = activeGeneration
        senderHandle = newHandle
        isTearingDown = false
        wasIntentionalOrPreempted = false
        if !serverCert.isEmpty {
            ephemeralPinnedCerts[device.id] = serverCert
            if !device.host.isEmpty {
                ephemeralPinnedCerts[device.host] = serverCert
            }
        }
        condition.unlock()

        oldPoller?.cancel()
        if let oldHandle {
            if dropPreviousAbruptly {
                qs_sender_drop_abruptly(oldHandle)
            } else {
                qs_sender_disconnect(oldHandle)
            }
        }

        startEventPoller(handle: newHandle, generation: gen)
    }

    private func startEventPoller(handle: OpaquePointer, generation: UInt64) {
        var workItem: DispatchWorkItem?
        workItem = DispatchWorkItem { [weak self] in
            var buf = [CChar](repeating: 0, count: 2048)
            while let self {
                if workItem?.isCancelled == true { break }

                self.condition.lock()
                let isCurrent = (self.activeGeneration == generation && self.senderHandle == handle && !self.isTearingDown)
                self.condition.unlock()
                guard isCurrent else { break }

                let status = qs_sender_poll_event(handle, 100, &buf, buf.count)
                if status == 1 {
                    let jsonStr = QuickScreenCoreFFI.stringFromCBuffer(buf)
                    let shouldContinue = self.handleSenderEventJSON(jsonStr, generation: generation)
                    if !shouldContinue { break }
                } else if status == 0 {
                    continue
                } else {
                    // QS_ERR_CLOSED (-14) or fatal poll error
                    self.emitConnectionDroppedOnceIfUnexpected(generation: generation)
                    break
                }
            }
        }

        condition.lock()
        if activeGeneration == generation && senderHandle == handle && !isTearingDown {
            pollerWorkItem = workItem
            condition.unlock()
            if let item = workItem {
                ffiQueue.async(execute: item)
            }
        } else {
            condition.unlock()
        }
    }

    private func handleSenderEventJSON(_ jsonStr: String, generation: UInt64) -> Bool {
        guard let data = jsonStr.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = dict["type"] as? String else {
            return true
        }

        let handler = currentEventHandler()
        switch type {
        case "preempted":
            let by = (dict["by_client_name"] as? String) ?? "其他设备"
            condition.lock()
            if activeGeneration == generation {
                wasIntentionalOrPreempted = true
            }
            condition.unlock()
            handler?(.preempted(byClientName: by))
            // Tear down local Rust handle cleanly so no leak occurs; never auto-reconnect!
            teardownActiveHandle(abrupt: true, markIntentional: true)
            return false

        case "terminated_by_host":
            let reason = (dict["reason"] as? String) ?? "force_disconnect"
            condition.lock()
            if activeGeneration == generation {
                wasIntentionalOrPreempted = true
            }
            condition.unlock()
            handler?(.terminatedByHost(reason: reason))
            // Host intentionally ended session; tear down cleanly with ZERO reconnect attempts!
            teardownActiveHandle(abrupt: true, markIntentional: true)
            return false

        case "force_idr":
            handler?(.forceKeyFrameRequested)
            return true

        case "bitrate_hint":
            if let kbps = dict["target_kbps"] as? Int {
                handler?(.bitrateHint(targetKbps: kbps))
            }
            return true

        case "connection_lost":
            emitConnectionDroppedOnceIfUnexpected(generation: generation)
            return false

        default:
            return true
        }
    }

    private func handlePotentialLinkDropStatus(_ status: Int32) {
        guard status == QS_ERR_IO || status == QS_ERR_CLOSED || status == QS_ERR_TIMEOUT else { return }
        condition.lock()
        let gen = activeGeneration
        condition.unlock()
        emitConnectionDroppedOnceIfUnexpected(generation: gen)
    }

    private func emitConnectionDroppedOnceIfUnexpected(generation: UInt64) {
        condition.lock()
        guard activeGeneration == generation,
              !wasIntentionalOrPreempted,
              !isTearingDown,
              dropNotifiedForGeneration != generation else {
            condition.unlock()
            return
        }
        dropNotifiedForGeneration = generation
        let handler = eventHandler
        condition.unlock()

        handler?(.connectionDropped)
    }

    private func withActiveHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
        condition.lock()
        guard !isTearingDown, let h = senderHandle else {
            condition.unlock()
            return nil
        }
        inFlightSendOrControlCalls += 1
        condition.unlock()

        defer {
            condition.lock()
            inFlightSendOrControlCalls -= 1
            if inFlightSendOrControlCalls == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }
        return body(h)
    }

    private func teardownActiveHandle(abrupt: Bool, markIntentional: Bool) {
        condition.lock()
        if markIntentional {
            wasIntentionalOrPreempted = true
        }
        let h = senderHandle
        let poller = pollerWorkItem
        senderHandle = nil
        pollerWorkItem = nil
        isTearingDown = true
        activeGeneration &+= 1
        while inFlightSendOrControlCalls > 0 {
            condition.wait()
        }
        isTearingDown = false
        condition.unlock()

        poller?.cancel()
        if let h {
            if abrupt {
                qs_sender_drop_abruptly(h)
            } else {
                qs_sender_disconnect(h)
            }
        }
    }

    private func expectedCertFingerprint(for device: DiscoveredDevice) -> String? {
        if let stored = certStore?.expectedFingerprint(forDeviceID: device.id, host: device.host) {
            return stored
        }
        condition.lock()
        defer { condition.unlock() }
        return ephemeralPinnedCerts[device.id] ?? ephemeralPinnedCerts[device.host]
    }

    private func currentEventHandler() -> (@Sendable (TransportEvent) -> Void)? {
        condition.lock()
        defer { condition.unlock() }
        return eventHandler
    }

    private static func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let string {
            return string.withCString { body($0) }
        } else {
            return body(nil)
        }
    }
}
