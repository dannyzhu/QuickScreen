import Foundation
import Darwin

/// A single-address HTTP listener. Each request is bounded in size and lifetime.
/// The LAN and loopback handlers are intentionally separate.
final class ReceiverHTTP: Sendable {
    struct Request: Sendable {
        let line: String
        let headers: [String: String]
        let body: Data
        var preview: Data?
    }

    struct Response: Sendable {
        let status: Int
        let mime: String
        let data: Data

        init(_ status: Int, _ data: Data = Data(), mime: String = "application/json") {
            self.status = status
            self.data = data
            self.mime = mime
        }
    }

    typealias Handler = @MainActor @Sendable (Request) -> Response
    let port: UInt16
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "QuickScreen.web.accept")

    init(host: String, port: UInt16, mediaToken: String? = nil, handle: @escaping Handler) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var valid = false
        defer { if !valid { Darwin.close(fd) } }
        // A just-served guide can leave a connection in TIME_WAIT when the
        // receiver is toggled. Do not enable SO_REUSEPORT for live listeners.
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw POSIXError(.EINVAL) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw POSIXError(.EINVAL) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, size) == 0, Darwin.listen(fd, 12) == 0,
                      getsockname(fd, $0, &size) == 0,
                      fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EADDRINUSE) }
            }
        }
        self.port = UInt16(bigEndian: address.sin_port)
        let expected = "\(host):\(self.port)"
        let pool = DispatchSemaphore(value: 12)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler {
            let socket = Darwin.accept(fd, nil, nil)
            guard socket >= 0 else { return }
            guard pool.wait(timeout: .now()) == .success else { Darwin.close(socket); return }
            DispatchQueue.global(qos: .utility).async {
                defer { Darwin.close(socket); pool.signal() }
                guard var request = Self.receive(socket, host: expected, mediaToken: mediaToken) else { return }
                if Self.isUpload(request.line), mediaToken != nil {
                    request.preview = ReceiverMedia.preview(request.body)
                } else if let mediaToken, request.headers["authorization"] == "Bearer " + mediaToken,
                          request.line.hasPrefix("GET /api/v1/media/thumbnail/") {
                    request.preview = ReceiverMedia.stockPreview(for: request.line)
                }
                let ready = request
                let response = DispatchQueue.main.sync { handle(ready) }
                Self.write(response, to: socket)
            }
        }
        valid = true
        source.resume()
    }

    func stop() {
        source.cancel()
        queue.sync {}
    }

    deinit { source.cancel() }

    private static func isUpload(_ line: String) -> Bool {
        line == "POST /api/v1/media/logo HTTP/1.1" || line == "POST /api/v1/media/wallpapers HTTP/1.1"
    }

    private static func receive(_ fd: Int32, host: String, mediaToken: String?) -> Request? {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var t = timeval(tv_sec: 3, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &t, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = fcntl(fd, F_SETFL, 0)
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        let deadline = ContinuousClock.now + .seconds(3)
        while data.count < 65536 && ContinuousClock.now < deadline {
            let n = Darwin.read(fd, &bytes, bytes.count)
            guard n > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(n))
            guard let end = data.range(of: Data([13,10,13,10])) else { continue }
            guard end.lowerBound < 16384, let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
            let lines = head.components(separatedBy: "\r\n")
            var headers = [String: String]()
            for line in lines.dropFirst() {
                let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, headers[pair[0].lowercased()] == nil else { return nil }
                headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces)
            }
            let upload = isUpload(lines[0]) && mediaToken != nil && host.hasPrefix("127.0.0.1:") &&
                headers["authorization"] == "Bearer " + (mediaToken ?? "") && headers["origin"] == "http://" + host
            let limit = upload ? ReceiverMedia.uploadLimit : 32768
            guard headers["host"] == host, headers["transfer-encoding"] == nil,
                  let count = Int(headers["content-length"] ?? "0"), (0...limit).contains(count) else { return nil }
            let total = end.upperBound + count
            while data.count < total {
                guard ContinuousClock.now < deadline else { return nil }
                let length = min(total - data.count, bytes.count)
                let n = Darwin.read(fd, &bytes, length)
                guard n > 0 else { return nil }
                data.append(contentsOf: bytes.prefix(n))
            }
            return Request(line: lines[0], headers: headers, body: data.subdata(in: end.upperBound..<total))
        }
        return nil
    }

    private static func write(_ response: Response, to fd: Int32) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: response.status)
        let headers = [
            "HTTP/1.1 \(response.status) \(reason)",
            "Content-Type: \(response.mime); charset=utf-8",
            "Content-Length: \(response.data.count)",
            "Cache-Control: no-store",
            "Connection: close",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src 'self' blob: data:; frame-ancestors 'none'; base-uri 'none'",
            "X-Content-Type-Options: nosniff", "", ""
        ]
        let wire = Data(headers.joined(separator: "\r\n").utf8) + response.data
        wire.withUnsafeBytes { buf in
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                guard n > 0 else { break }
                offset += n
            }
        }
    }
}
