import AVFoundation
import Foundation
import CryptoKit
import Darwin

private func escapeXML(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}

private struct UPnPService {
    let name: String
    // Input/output arguments reference the corresponding UPnP state variable.
    let actions: [(String, String, String)]
    var path: String { name.lowercased() }
    var urn: String { "urn:schemas-upnp-org:service:\(name):1" }
    var description: String {
        """
        <service><serviceType>\(urn)</serviceType><serviceId>urn:upnp-org:serviceId:\(name)</serviceId>
        <SCPDURL>/dlna/scpd/\(path).xml</SCPDURL><controlURL>/dlna/control/\(path)</controlURL>
        <eventSubURL>/dlna/event/\(path)</eventSubURL></service>
        """
    }
    var scpd: String {
        var variables = Set<String>()
        func arguments(_ names: String, _ direction: String) -> String {
            names.split(separator: " ").map { name in
                variables.insert(String(name))
                return "<argument><name>\(name)</name><direction>\(direction)</direction><relatedStateVariable>\(name)</relatedStateVariable></argument>"
            }.joined()
        }
        let list = actions.map { action, input, output in
            let args = arguments(input, "in") + arguments(output, "out")
            return "<action><name>\(action)</name>" + (args.isEmpty ? "" : "<argumentList>\(args)</argumentList>") + "</action>"
        }.joined()
        let states = variables.sorted().map { value in
            let type = switch value {
            case "InstanceID", "NrTracks", "Track": "ui4"
            case "CurrentVolume","DesiredVolume": "ui2"
            case "CurrentMute","DesiredMute": "boolean"
            case "RelCount","AbsCount": "i4"
            default: "string"
            }
            return "<stateVariable sendEvents=\"no\"><name>\(value)</name><dataType>\(type)</dataType></stateVariable>"
        }.joined()
        let event = name == "ConnectionManager" ? "SinkProtocolInfo" : "LastChange"
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scpd xmlns="urn:schemas-upnp-org:service-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>
        <actionList>\(list)</actionList><serviceStateTable>\(states)
        <stateVariable sendEvents="yes"><name>\(event)</name><dataType>string</dataType></stateVariable>
        </serviceStateTable></scpd>
        """
    }
    static let all = [
        UPnPService(name: "AVTransport", actions: [
            ("SetAVTransportURI","InstanceID CurrentURI CurrentURIMetaData",""),
            ("Play","InstanceID Speed",""), ("Pause","InstanceID",""), ("Stop","InstanceID",""),
            ("Seek","InstanceID Unit Target",""),
            ("GetTransportInfo","InstanceID","CurrentTransportState CurrentTransportStatus CurrentSpeed"),
            ("GetPositionInfo","InstanceID","Track TrackDuration TrackMetaData TrackURI RelTime AbsTime RelCount AbsCount"),
            ("GetMediaInfo","InstanceID","NrTracks MediaDuration CurrentURI CurrentURIMetaData NextURI NextURIMetaData PlayMedium RecordMedium WriteStatus"),
            ("GetTransportSettings","InstanceID","PlayMode RecQualityMode"),
            ("GetDeviceCapabilities","InstanceID","PlayMedia RecMedia RecQualityModes"),
            ("GetCurrentTransportActions","InstanceID","Actions")
        ]),
        UPnPService(name: "RenderingControl", actions: [
            ("GetMute","InstanceID Channel","CurrentMute"), ("SetMute","InstanceID Channel DesiredMute",""),
            ("GetVolume","InstanceID Channel","CurrentVolume"), ("SetVolume","InstanceID Channel DesiredVolume","")
        ]),
        UPnPService(name: "ConnectionManager", actions: [
            ("GetProtocolInfo","","Source Sink"), ("GetCurrentConnectionIDs","","ConnectionIDs"),
            ("GetCurrentConnectionInfo","ConnectionID","RcsID AVTransportID ProtocolInfo PeerConnectionManager PeerConnectionID Direction Status")
        ])
    ]
}

private struct RendererRequest: Sendable {
    let method: String
    let path: String
    let headers: [String:String]
    let body: Data
    let peer: String

    static func read(_ fd: Int32, from peer: String) -> Self? {
        let deadline = ContinuousClock.now + .seconds(5)
        var bytes = Data()
        let separator = Data("\r\n\r\n".utf8)
        var chunk = [UInt8](repeating: 0, count: 4096)
        func append() -> Bool {
            guard ContinuousClock.now < deadline else { return false }
            let count = Darwin.recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { return false }
            bytes.append(contentsOf: chunk.prefix(count))
            return true
        }
        while bytes.range(of: separator) == nil {
            guard bytes.count < 16384, append() else { return nil }
        }
        guard let end = bytes.range(of: separator), end.lowerBound < 16384,
              let head = String(data: bytes[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return nil }
        var headers = [String:String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { return nil }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil, headers["origin"] == nil,
              let size = Int(headers["content-length"] ?? "0"), (0...262144).contains(size) else { return nil }
        while bytes.count < end.upperBound + size { guard append() else { return nil } }
        return Self(method: String(first[0]), path: String(first[1].prefix(while: { $0 != "?" })),
                    headers: headers, body: Data(bytes[end.upperBound...].prefix(size)), peer: peer)
    }
}

private struct RendererResponse: Sendable {
    let body: String
    var code = "200 OK"
    var headers = ""

    func send(_ fd: Int32, head: Bool) {
        let response = "HTTP/1.1 \(code)\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nServer: macOS UPnP/1.0 QuickScreen/2\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\(headers)\r\n"
        Data((response + (head ? "" : body)).utf8).withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, start + offset, raw.count - offset, 0)
                guard n > 0 else { return }
                offset += n
            }
        }
    }
}

private func bindSocket(_ fd: Int32, _ ip: in_addr, _ port: UInt16) -> Bool {
    var local = sockaddr_in()
    local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    local.sin_family = sa_family_t(AF_INET)
    local.sin_addr = ip
    local.sin_port = port.bigEndian
    return withUnsafePointer(to: &local) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// A cancellation handler on the main queue cannot run during a rapid series
/// of synchronous start/stop calls. Reclaim descriptors on a separate queue.
/// Each readable descriptor queues at most one main-actor delivery.
private final class RendererSocket: @unchecked Sendable {
    let fd: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var pending = false

    init(_ fd: Int32, action: @escaping @MainActor @Sendable () -> Void) {
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.deliver(action) }
        source.resume()
    }

    private func deliver(_ action: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock {
            guard !source.isCancelled, !pending else { return }
            pending = true
            source.suspend()
            Task { @MainActor [weak self] in
                guard let self, !source.isCancelled else { return }
                action()
                lock.withLock { resumeIfNeeded() }
            }
        }
    }

    private func resumeIfNeeded() {
        if pending { pending = false; source.resume() }
    }

    func cancel() {
        lock.withLock { source.cancel(); resumeIfNeeded() }
    }

    deinit { cancel() }
}

@MainActor
public final class MacDLNA {
    public var allowed: (() -> Bool)?
    public var allowTakeover: (() -> Bool)?
    public private(set) var controlURL: URL?
    private let player: ReceiverPlayer
    private weak var ownedItem: AVPlayerItem?
    private var owner: String?
    public var ownsStream: Bool { ownedItem != nil && ownedItem === player.player.currentItem }
    private var http: RendererSocket?
    private var ssdp: RendererSocket?
    private var announcements: DispatchSourceTimer?
    private var generation = 0
    private var attempt = 0
    private var subscriptions = [String: Subscription]()
    private var notifications: Task<Void, Never>?
    private var connections = 0
    private var name = ""
    private var udn = ""
    private static let deviceType = "urn:schemas-upnp-org:device:MediaRenderer:1"

    private let discoveryPort: UInt16
    public convenience init(player: ReceiverPlayer) { self.init(player: player, discoveryPort: 1900) }

    init(player: ReceiverPlayer, discoveryPort: UInt16) {
        self.player = player
        self.discoveryPort = discoveryPort
    }

    var boundDiscoveryPort: UInt16? { ssdp.flatMap { Self.boundPort($0.fd) } }

    private static func boundPort(_ fd: Int32) -> UInt16? {
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let resolved = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: local.sin_port)
        return resolved == 0 && port > 0 ? port : nil
    }

    public func start(name: String, host: String, id: String) throws {
        stop()
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1, ip.s_addr != INADDR_ANY, !id.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        let digest = SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }
        udn = "uuid:" + [0..<4,4..<6,6..<8,8..<10,10..<16].map { digest[$0].joined() }.joined(separator: "-")
        self.name = name
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        // Repeated teardown can leave all preferred ports in TIME_WAIT.
        // The controller always receives the bound port in LOCATION.
        let bound = (9988...9998).contains { bindSocket(fd, ip, UInt16($0)) } || bindSocket(fd, ip, 0)
        guard bound, let port = Self.boundPort(fd), listen(fd, 12) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              let url = URL(string: "http://\(host):\(port)/dlna/device.xml") else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        controlURL = url
        http = RendererSocket(fd) { [weak self] in self?.acceptRequest(fd) }
        do { try discover(ip) } catch { stop(); throw error }
    }

    public func stop() {
        generation &+= 1
        notifications?.cancel()
        notifications = nil
        subscriptions.removeAll()
        if ownsStream { player.stop() }
        ownedItem = nil
        owner = nil
        if let ssdp { advertise(ssdp.fd, active: false) }
        announcements?.cancel()
        announcements = nil
        ssdp?.cancel()
        ssdp = nil
        http?.cancel()
        http = nil
        controlURL = nil
    }

    private func acceptRequest(_ socket: Int32) {
        var remote = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = withUnsafeMutablePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(socket, $0, &len) }
        }
        guard fd >= 0 else { return }
        guard connections < 12 else { close(fd); return }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var yes: Int32 = 1
        _ = fcntl(fd, F_SETFL, 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let peer = String(cString: inet_ntoa(remote.sin_addr))
        guard Self.isLocal(remote.sin_addr) else { close(fd); return }
        connections += 1
        Task.detached { [weak self, generation] in
            defer {
                close(fd)
                Task { @MainActor [weak self] in self?.connections -= 1 }
            }
            guard let request = RendererRequest.read(fd, from: peer),
                  let response = await self?.route(request, generation: generation) else { return }
            response.send(fd, head: request.method == "HEAD")
        }
    }

    private func route(_ request: RendererRequest, generation: Int) async -> RendererResponse? {
        guard generation == self.generation else { return nil }
        if ["GET","HEAD"].contains(request.method) {
            if request.path == "/dlna/device.xml" {
                return RendererResponse(body: """
                <?xml version="1.0" encoding="UTF-8"?>
                <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>
                <device><deviceType>\(Self.deviceType)</deviceType><friendlyName>\(escapeXML(name))</friendlyName>
                <manufacturer>QuickScreen</manufacturer><modelName>QuickScreen</modelName><UDN>\(udn)</UDN>
                <serviceList>\(UPnPService.all.map(\.description).joined())</serviceList></device></root>
                """)
            }
            if let service = UPnPService.all.first(where: { "/dlna/scpd/\($0.path).xml" == request.path }) {
                return RendererResponse(body: service.scpd)
            }
        }
        if ["SUBSCRIBE", "UNSUBSCRIBE"].contains(request.method),
           let service = UPnPService.all.first(where: { "/dlna/event/\($0.path)" == request.path }) {
            return subscribe(request, service)
        }
        if request.method == "POST", let service = UPnPService.all.first(where: { "/dlna/control/\($0.path)" == request.path }) {
            return await control(request, service)
        }
        return RendererResponse(body: "", code: "404 Not Found")
    }
}

private extension RendererResponse {
    static func soap(_ payload: String, failure: Bool = false) -> Self {
        RendererResponse(body: """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>\(payload)</s:Body></s:Envelope>
        """, code: failure ? "500 Internal Server Error" : "200 OK", headers: "EXT:\r\n")
    }
    static func fault(_ code: Int, _ message: String) -> Self {
        soap("""
        <s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring>
        <detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>\(code)</errorCode>
        <errorDescription>\(message)</errorDescription></UPnPError></detail></s:Fault>
        """, failure: true)
    }
}

private extension MacDLNA {
    func control(_ req: RendererRequest, _ service: UPnPService) async -> RendererResponse {
        guard let xml = String(data: req.body, encoding: .utf8), !xml.utf8.contains(0),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let doc = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
              let envelope = doc.rootElement(), envelope.localName == "Envelope",
              let body = envelope.children?.first(where: { $0.localName == "Body" }),
              let node = body.children?.first(where: { $0.kind == .element }),
              let action = node.localName, node.uri == service.urn,
              service.actions.contains(where: { $0.0 == action }) else {
            return .fault(401, "Invalid Action")
        }
        if let header = req.headers["soapaction"],
           header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) != service.urn + "#" + action {
            return .fault(401, "Invalid Action")
        }
        func value(_ key: String) -> String {
            node.children?.first(where: { $0.localName == key })?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        guard ["","0"].contains(value("InstanceID")) else { return .fault(718, "Invalid InstanceID") }
        func success(_ arguments: [(String,String)] = []) -> RendererResponse {
            let payload = arguments.map { "<\($0.0)>\(escapeXML($0.1))</\($0.0)>" }.joined()
            return .soap("<u:\(action)Response xmlns:u=\"\(service.urn)\">\(payload)</u:\(action)Response>")
        }
        let denied = RendererResponse.fault(701, "Transition not available")
        let bad = RendererResponse.fault(402, "Invalid Args")
        let current = ownsStream && owner == req.peer
        let protocols = Self.protocols
        let state = !current ? "STOPPED" : player.isPlaying ? "PLAYING" : "PAUSED_PLAYBACK"
        let duration = Self.formatTime(current ? player.duration : 0)
        switch action {
        case "GetProtocolInfo": return success([("Source",""),("Sink",protocols)])
        case "GetCurrentConnectionIDs": return success([("ConnectionIDs", current ? "0" : "")])
        case "GetCurrentConnectionInfo":
            return success([("RcsID","0"), ("AVTransportID","0"), ("ProtocolInfo","http-get:*:*:*"),
                            ("PeerConnectionManager",""), ("PeerConnectionID","-1"), ("Direction","Input"), ("Status","OK")])
        case "GetTransportInfo":
            return success([("CurrentTransportState",state),("CurrentTransportStatus","OK"),
                            ("CurrentSpeed",current ? String(format: "%g", player.rate) : "1")])
        case "GetPositionInfo":
            let position = Self.formatTime(current ? player.position : 0)
            return success([("Track",current ? "1":"0"),("TrackDuration",duration),("TrackMetaData",""),("TrackURI",""),
                            ("RelTime",position),("AbsTime",position),("RelCount","0"),("AbsCount","0")])
        case "GetMediaInfo":
            return success([("NrTracks",current ? "1":"0"),("MediaDuration",duration),("CurrentURI",""),("CurrentURIMetaData",""),
                            ("NextURI",""),("NextURIMetaData",""),("PlayMedium","NETWORK"),("RecordMedium","NOT_IMPLEMENTED"),
                            ("WriteStatus","NOT_IMPLEMENTED")])
        case "GetTransportSettings": return success([("PlayMode","NORMAL"),("RecQualityMode","NOT_IMPLEMENTED")])
        case "GetDeviceCapabilities": return success([("PlayMedia","NETWORK"),("RecMedia","NOT_IMPLEMENTED"),("RecQualityModes","NOT_IMPLEMENTED")])
        case "GetCurrentTransportActions": return success([("Actions",current ? "Play,Pause,Stop,Seek" : "")])
        case "GetVolume": return success([("CurrentVolume",String(Int((player.volume * 100).rounded())))])
        case "GetMute": return success([("CurrentMute",player.muted ? "1":"0")])
        case "SetAVTransportURI":
            func mayStart() -> Bool {
                allowed?() != false && (!ownsStream || owner == req.peer || allowTakeover?() == true)
            }
            guard mayStart() else { return denied }
            attempt &+= 1
            let raw = value("CurrentURI")
            if raw.isEmpty || raw == "null" {
                guard current || !player.isActive else { return denied }
                if current { player.stop() }
                return success()
            }
            guard let url = URL(string: raw), player.accepts(url),
                  let host = url.host?.lowercased(), Self.safeHost(host, peer: req.peer) else {
                return .fault(714,"Illegal MIME-type")
            }
            let before = player.player.currentItem
            let epoch = generation, token = attempt
            guard let destination = await player.validatedURL(url, peer: req.peer),
                  generation == epoch, attempt == token, player.player.currentItem === before,
                  mayStart() else { return denied }
            player.play(destination) { item in
                ownedItem = item
                owner = req.peer
            }
            guard ownsStream, player.player.currentItem !== before else { return denied }
        default:
            guard current else { return denied }
            switch action {
            case "Play":
                let speed = value("Speed")
                let fractions: [String:Float] = ["5/4":1.25,"3/2":1.5,"7/4":1.75,"2/1":2,"1/1":1,"":1]
                guard let rate = fractions[speed] ?? Float(speed), [1,1.25,1.5,1.75,2].contains(rate) else {
                    return .fault(717, "Play speed not supported")
                }
                player.rate = rate
                player.resume()
            case "Pause": player.pause()
            case "Stop": attempt &+= 1; player.stop()
            case "Seek":
                guard ["REL_TIME","ABS_TIME"].contains(value("Unit")) else { return .fault(710,"Seek mode not supported") }
                let parts = value("Target").split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 3, let h = Int(parts[0]), (0...99999).contains(h),
                      let m = Int(parts[1]), (0..<60).contains(m),
                      let s = Double(parts[2]), (0..<60).contains(s), player.duration > 0 else {
                    return .fault(711,"Illegal seek target")
                }
                player.seek(Double(h*3600 + m*60) + s)
            case "SetVolume":
                guard let v = Int(value("DesiredVolume")), (0...100).contains(v) else { return bad }
                player.volume = Float(v) / 100
            case "SetMute":
                switch value("DesiredMute").lowercased() {
                case "true","1","yes": player.muted = true
                case "false","0","no": player.muted = false
                default: return bad
                }
            default: return .fault(401,"Invalid Action")
            }
        }
        return success()
    }

    static func safeHost(_ host: String, peer: String) -> Bool {
        if host == peer { return true }
        var addr = in_addr()
        if inet_aton(host, &addr) == 1 {
            let ip = UInt32(bigEndian: addr.s_addr)
            let a = ip >> 24, b = (ip >> 16) & 0xff
            return a > 0 && a < 224 && a != 10 && a != 127 && !(a == 169 && b == 254) &&
                !(a == 172 && (16...31).contains(b)) && !(a == 192 && b == 168)
        }
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name.contains(".") && !name.hasSuffix(".local") && !name.hasSuffix(".localhost") &&
            name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }
    static func formatTime(_ seconds: Double) -> String {
        let total = Int(min(359999999,max(0, seconds)))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

private extension MacDLNA {
    static func isLocal(_ addr: in_addr) -> Bool {
        let ip = UInt32(bigEndian: addr.s_addr)
        let a = ip >> 24, b = (ip >> 16) & 255
        return a == 127 || a == 10 || (a == 169 && b == 254) ||
            (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
    }

    static var multicast: sockaddr_in {
        var group = sockaddr_in()
        group.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        group.sin_family = sa_family_t(AF_INET)
        group.sin_addr.s_addr = inet_addr("239.255.255.250")
        group.sin_port = UInt16(1900).bigEndian
        return group
    }

    static func interfaceIndex(_ ip: in_addr) -> UInt32 {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return 0 }
        defer { freeifaddrs(head) }
        var cursor = list
        while let record = cursor?.pointee {
            defer { cursor = record.ifa_next }
            guard let addr = record.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let local = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if local.s_addr == ip.s_addr { return if_nametoindex(record.ifa_name) }
        }
        return 0
    }

    func discover(_ ip: in_addr) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw POSIXError(.EMFILE) }
        var index = Self.interfaceIndex(ip)
        var reuse: Int32 = 1
        var interface = ip
        var membership = ip_mreq(imr_multiaddr: Self.multicast.sin_addr, imr_interface: ip)
        guard setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, 4) == 0,
              setsockopt(socket, SOL_SOCKET, SO_REUSEPORT, &reuse, 4) == 0,
              fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
              index > 0, setsockopt(socket, IPPROTO_IP, IP_BOUND_IF, &index, 4) == 0,
              bindSocket(socket, in_addr(s_addr: INADDR_ANY), discoveryPort),
              setsockopt(socket, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0,
              setsockopt(socket, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 else {
            let error = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(socket)
            throw POSIXError(error)
        }
        ssdp = RendererSocket(socket) { [weak self] in self?.search(socket) }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in self?.advertise(socket, active: true) }
        timer.schedule(deadline: .now(), repeating: .seconds(25))
        announcements = timer
        timer.resume()
    }

    var targets: [String] { [udn, "upnp:rootdevice", Self.deviceType] + UPnPService.all.map(\.urn) }

    func send(_ fields: [String], to address: sockaddr_in, socket: Int32) {
        let text = fields.joined(separator: "\r\n") + "\r\n\r\n"
        _ = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.sendto(socket, text, text.utf8.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    func descriptors(for target: String) -> [String] {
        ["CACHE-CONTROL: max-age=90", "LOCATION: " + (controlURL?.absoluteString ?? ""),
         "SERVER: macOS UPnP/1.0 QuickScreen/2", "USN: " + udn + (target == udn ? "" : "::" + target)]
    }

    func advertise(_ fd: Int32, active: Bool) {
        for target in targets {
            let headers = ["NOTIFY * HTTP/1.1", "HOST: 239.255.255.250:1900","NT: " + target,
                           active ? "NTS: ssdp:alive" : "NTS: ssdp:byebye"]
            send(headers + descriptors(for: target), to: Self.multicast, socket: fd)
        }
    }

    func search(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 4096)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.recvfrom(fd, &bytes, bytes.count, 0, $0, &length)
            }
        }
        guard count > 0, count < bytes.count, Self.isLocal(sender.sin_addr),
              UInt16(bigEndian: sender.sin_port) >= 1024 else { return }
        let lines = String(decoding: bytes.prefix(count), as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.first == "M-SEARCH * HTTP/1.1" else { return }
        var headers = [String:String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard headers["man"] == "\"ssdp:discover\"", let st = headers["st"] else { return }
        for target in targets where st == "ssdp:all" || target.lowercased() == st {
            send(["HTTP/1.1 200 OK","EXT:","ST: " + target] + descriptors(for: target),
                 to: sender, socket: fd)
        }
    }
}

private final class EventDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private extension MacDLNA {
    static let protocols = ["video/mp4", "video/quicktime", "application/vnd.apple.mpegurl",
                            "application/x-mpegURL", "audio/mp4", "audio/mpeg", "audio/aac"]
        .map { "http-get:*:\($0):*" }.joined(separator: ",")
    struct Subscription {
        let peer: String
        let service: String
        let url: URL
        var expiry: ContinuousClock.Instant
        var sequence: UInt32 = 0
        var last = ""
        var pending: URLSessionDataTask?
    }

    func subscribe(_ req: RendererRequest, _ service: UPnPService) -> RendererResponse {
        let invalid = RendererResponse(body: "", code: "412 Precondition Failed")
        let now = ContinuousClock.now
        let timeout = min(7200, max(60, Int(req.headers["timeout"]?.split(separator: "-").last ?? "") ?? 1800))
        let expiry = now + .seconds(timeout)
        let sid: String
        if let id = req.headers["sid"] {
            guard let sub = subscriptions[id], sub.peer == req.peer, sub.service == service.name,
                  sub.expiry > now, req.headers["nt"] == nil, req.headers["callback"] == nil else { return invalid }
            if req.method == "UNSUBSCRIBE" {
                subscriptions.removeValue(forKey: id)?.pending?.cancel()
                return RendererResponse(body: "")
            }
            subscriptions[id]?.expiry = expiry
            sid = id
        } else {
            guard req.method == "SUBSCRIBE", req.headers["nt"] == "upnp:event",
                  subscriptions.count < 24, subscriptions.values.filter({ $0.peer == req.peer }).count < 6,
                  let callback = req.headers["callback"], callback.first == "<", callback.last == ">",
                  let url = URL(string: String(callback.dropFirst().dropLast()), encodingInvalidCharacters: false),
                  url.scheme == "http", url.host == req.peer, let port = url.port, (1024...65535).contains(port),
                  url.user == nil, url.password == nil, url.fragment == nil else { return invalid }
            sid = "uuid:" + UUID().uuidString.lowercased()
            subscriptions[sid] = Subscription(peer: req.peer, service: service.name, url: url, expiry: expiry)
            if notifications == nil {
                notifications = Task { [weak self] in
                    let config = URLSessionConfiguration.ephemeral
                    config.timeoutIntervalForResource = 2
                    config.connectionProxyDictionary = [:]
                    config.httpCookieStorage = nil
                    config.urlCredentialStorage = nil
                    let session = URLSession(configuration: config, delegate: EventDelegate(), delegateQueue: nil)
                    defer { session.invalidateAndCancel() }
                    do {
                        try await Task.sleep(for: .milliseconds(60))
                        while !Task.isCancelled, let self {
                            self.publish(on: session)
                            if self.subscriptions.isEmpty { self.notifications = nil; return }
                            try await Task.sleep(for: .milliseconds(500))
                        }
                    } catch {}
                }
            }
        }
        return RendererResponse(body: "", headers: "SID: \(sid)\r\nTIMEOUT: Second-\(timeout)\r\n")
    }

    func publish(on session: URLSession) {
        for (id, sub) in subscriptions {
            if sub.expiry <= .now {
                subscriptions.removeValue(forKey: id)?.pending?.cancel()
                continue
            }
            guard sub.pending?.state != .running else { continue }
            let detail: String
            switch sub.service {
            case "AVTransport":
                let active = owner == sub.peer && ownsStream
                let state = !active ? "STOPPED" : player.isPlaying ? "PLAYING" : "PAUSED_PLAYBACK"
                detail = lastChange("AVT", "<TransportState val=\"\(state)\"/><TransportStatus val=\"OK\"/>")
            case "RenderingControl":
                detail = lastChange("RCS", "<Volume channel=\"Master\" val=\"\(Int((player.volume * 100).rounded()))\"/><Mute channel=\"Master\" val=\"\(player.muted ? 1 : 0)\"/>")
            default: detail = "<SinkProtocolInfo>\(Self.protocols)</SinkProtocolInfo>"
            }
            guard detail != sub.last else { continue }
            var request = URLRequest(url: sub.url)
            request.httpMethod = "NOTIFY"
            request.allHTTPHeaderFields = ["NT":"upnp:event", "NTS":"upnp:propchange",
                "SID":id, "SEQ":String(sub.sequence), "Content-Type":"text/xml; charset=utf-8"]
            request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0"><e:property>\(detail)</e:property></e:propertyset>
            """.utf8)
            let task = session.dataTask(with: request)
            subscriptions[id]?.pending = task
            subscriptions[id]?.sequence = sub.sequence == UInt32.max ? 1 : sub.sequence + 1
            subscriptions[id]?.last = detail
            task.resume()
        }
    }

    func lastChange(_ service: String, _ detail: String) -> String {
        let event = "<Event xmlns=\"urn:schemas-upnp-org:metadata-1-0/\(service)/\"><InstanceID val=\"0\">\(detail)</InstanceID></Event>"
        return "<LastChange>\(escapeXML(event))</LastChange>"
    }
}
