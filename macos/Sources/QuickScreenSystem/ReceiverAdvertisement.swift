import Darwin
import Foundation
import QuickScreenKit

@MainActor final class ReceiverAdvertisement {
    private var service: NetService?
    private var publishedName = ""
    private var lastTXT: Data?

    func update(_ device: DiscoveredDevice?) {
        guard let d = device, d.host != "127.0.0.1" else { stop(); return }
        if service == nil || publishedName != d.roomName {
            stop()
            service = NetService(domain: "local.", type: "_quickscreen._tcp.", name: d.roomName, port: Int32(d.port))
            publishedName = d.roomName
        }
        var txt = [
            "v": "1", "id": d.id, "room": d.roomName, "org": "QuickScreen", "platform": "macos",
            "codecs": "h265,h264", "max_res": d.maxResolution, "web_port": String(d.webPort ?? 0),
            "pin": d.requiresPin ? "1" : "0", "busy": d.isBusy ? "1" : "0",
            "preempt": d.preemptionPolicy.rawValue, "ver": d.appVersion
        ]
        txt["display_px"] = d.displayPixels
        txt["codec_caps"] = d.codecCapabilities
        let data = NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) })
        guard data != lastTXT else { return }
        _ = service?.setTXTRecord(data)
        if lastTXT == nil { service?.publish() }
        lastTXT = data
    }

    func stop() {
        service?.stop()
        service = nil
        lastTXT = nil
    }

    isolated deinit { stop() }

    // Ask the kernel which source address is used for local multicast. No packet is sent.
    static func address() throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENETDOWN) }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(5353).bigEndian
        addr.sin_addr.s_addr = inet_addr("224.0.0.251")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { raw in
            try raw.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.connect(fd, $0, len) == 0, getsockname(fd, $0, &len) == 0
                else { throw POSIXError(.ENETDOWN) }
            }
        }
        let ip = addr.sin_addr.s_addr.bigEndian
        guard ip >> 24 == 10 || ip >> 16 == 0xc0a8 || ip >> 20 == 0xac1 || ip >> 16 == 0xa9fe
        else { throw POSIXError(.EADDRNOTAVAIL) }
        return String(cString: inet_ntoa(addr.sin_addr))
    }
}
