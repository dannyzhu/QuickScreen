import AppKit
import CoreWLAN
import Darwin
import SystemConfiguration
import VideoToolbox

enum ReceiverLink: Sendable, Equatable {
    case lan, ethernet
    case wifi(band: String?, signal: Int?, speed: Int?)

    var diagnostics: String {
        switch self {
        case .lan: return "局域网"
        case .ethernet: return "有线网络"
        case let .wifi(band, signal, speed):
            let details = [band.map { $0 + "Hz" }, signal.map { "\($0)dBm" },
                           speed.map { "\($0)Mbps" }].compactMap { $0 }
            return details.isEmpty ? "Wi-Fi" : "Wi-Fi (" + details.joined(separator: " · ") + ")"
        }
    }

    func standby(publicSSID: String?) -> String {
        switch self {
        case .lan: return "局域网已连接"
        case .ethernet: return "有线网络已连接"
        case let .wifi(band, _, _):
            let name = publicSSID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = name.isEmpty ? "Wi-Fi 已连接" : "Wi-Fi: " + name
            return label + (band.map { " (\($0))" } ?? "")
        }
    }
}

/// Receiver-side HUD and standby footer. No DNS, peer probes, network names, serials or user-supplied labels.
@MainActor
final class ReceiverSystemMetrics {
    private static let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
    private static let total = ProcessInfo.processInfo.physicalMemory
    private static let device = "Apple " + (sysctlText("hw.model") ?? "Mac") +
        (sysctlText("hw.targettype").map { " (\($0))" } ?? "")
    private static let processor = sysctlText("machdep.cpu.brand_string") ?? "CPU"
    private static let frequency: String? = {
        var hz: UInt64 = 0
        var bytes = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.cpufrequency", &hz, &bytes, nil, 0) == 0, hz > 0 else { return nil }
        return String(format: "%.2f GHz", Double(hz) / 1e9)
    }()
    private var previous: (time: UInt64, ticks: [UInt32], app: Double?)?
    private var lastHostUsage: (time: UInt64, percent: Int)?
    private var cpuSummary = ""
    private var interfaceName: String?
    private var link = "局域网"
    private var nextLinkSample = ContinuousClock.Instant.now
    private var samplePending = false
    private static let system: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let build = [sysctlText("kern.osversion"), sysctlText("hw.machine")].compactMap { $0 }.joined(separator: " · ")
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(build))"
    }()
    private static let decoders: String = {
        // VT advertises codec availability, not a guaranteed resolution or frame rate.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        let choices = [(kCMVideoCodecType_HEVC, "H.265"), (kCMVideoCodecType_H264, "H.264"),
                       (kCMVideoCodecType_VP9, "VP9"), (kCMVideoCodecType_AV1, "AV1")]
        let names = choices.compactMap { codec, name in VTIsHardwareDecodeSupported(codec) ? name : nil }
        return "VideoToolbox · " + (names.isEmpty ? "未报告硬件解码能力" : names.joined(separator: " · "))
    }()

    func lines(window: NSWindow?, host: String) -> [String] {
        let port = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        return [display(window), Self.device, Self.system, network(host),
                cpu(port), memory(port), Self.decoders]
    }

    private func network(_ host: String) -> String {
        guard let local = Self.boundAddress(host) else {
            interfaceName = nil
            return "网络未连接 | IP --"
        }
        if local.loopback { return "本机回环 | IP " + host }
        let name = local.name
        if interfaceName != name {
            interfaceName = name
            link = "局域网"
            nextLinkSample = .now
        }
        if !samplePending && .now >= nextLinkSample {
            samplePending = true
            nextLinkSample = .now + .seconds(5)
            // SystemConfiguration and CoreWLAN use XPC. Never stall the display queue.
            Task { [weak self] in
                let value = await Task.detached(priority: .utility) { Self.readLink(name) }.value
                guard let self else { return }
                self.samplePending = false
                if self.interfaceName == name { self.link = value.diagnostics }
            }
        }
        return link + " | IP " + host
    }

    nonisolated private static func boundAddress(_ host: String) -> (name: String, loopback: Bool)? {
        guard !host.isEmpty, host.utf8.count <= 64 else { return nil }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return nil }
        defer { freeifaddrs(head) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var node: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = node?.pointee {
            node = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)),
                  getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0,
                  buffer.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) == host else { continue }
            return (String(cString: entry.ifa_name), entry.ifa_flags & UInt32(IFF_LOOPBACK) != 0)
        }
        return nil
    }

    nonisolated static func standbyLink(host: String) -> ReceiverLink {
        guard let local = boundAddress(host), !local.loopback else { return .lan }
        return readLink(local.name)
    }

    nonisolated private static func readLink(_ name: String) -> ReceiverLink {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface],
              let current = interfaces.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == name }),
              let type = SCNetworkInterfaceGetInterfaceType(current) as String? else { return .lan }
        if type == kSCNetworkInterfaceTypeEthernet as String { return .ethernet }
        guard type == kSCNetworkInterfaceTypeIEEE80211 as String else { return .lan }
        let wifi = CWWiFiClient.shared().interface(withName: name)
        let band: String? = switch wifi?.wlanChannel()?.channelBand {
        case .band2GHz: "2.4G"
        case .band5GHz: "5G"
        case .band6GHz: "6G"
        default: nil
        }
        let rssi = wifi?.rssiValue() ?? 0, rate = wifi?.transmitRate() ?? 0
        return .wifi(band: band, signal: (-115 ... -1).contains(rssi) ? rssi : nil,
                     speed: rate.isFinite && rate >= 1 && rate < 1_000_000 ? Int(rate.rounded()) : nil)
    }

    static func displayMode(_ screen: NSScreen?) -> String {
        guard let screen else { return "显示器未连接" }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let mode = (screen.deviceDescription[key] as? NSNumber).flatMap { CGDisplayCopyDisplayMode($0.uint32Value) }
        let active = screen.convertRectToBacking(screen.frame)
        let w = mode?.pixelWidth ?? Int(active.width), h = mode?.pixelHeight ?? Int(active.height)
        let tier: String = switch (max(w, h), min(w, h)) {
        case (7680..., 4320...): "8K "
        case (6016..., 3384...): "6K "
        case (5120..., 2880...): "5K "
        case (3840..., 2160...): "4K "
        case (2560..., 1440...): "2K "
        case (1920..., 1080...): "1080p "
        case (1280..., 720...): "720p "
        default: ""
        }
        let rate = mode?.refreshRate ?? 0
        let refresh = rate > 0 ? "\(Int(rate.rounded()))Hz" : "最高\(screen.maximumFramesPerSecond)Hz"
        return "\(tier)\(w)×\(h)@\(refresh)"
    }

    private func display(_ window: NSWindow?) -> String {
        guard let screen = window?.screen ?? NSScreen.main else { return "显示器未连接" }
        let base = Self.displayMode(screen)
        guard let view = window?.contentView else { return base }
        let pixels = view.convertToBacking(view.bounds)
        let density = String(format: "%.1f", window?.backingScaleFactor ?? screen.backingScaleFactor)
        var summary = "\(base) (UI \(Int(pixels.width))×\(Int(pixels.height)) · \(density)x)"
        guard let poster = view.layer?.sublayers?.first(where: { $0.name == "WallpaperSurface" }),
              !poster.isHidden, let layer = poster.sublayers?.last, let contents = layer.contents,
              CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return summary }
        let image = contents as! CGImage
        let rendered = view.convertToBacking(poster.frame)
        let extended: Bool
        if #available(macOS 26, *) { extended = layer.preferredDynamicRange != .standard }
        else { extended = layer.wantsExtendedDynamicRangeContent }
        let output = extended ? (screen.maximumExtendedDynamicRangeColorComponentValue > 1 ? "HDR" : "HDR→SDR") : "SDR"
        summary += "\n壁纸渲染 \(Int(rendered.width))×\(Int(rendered.height)) · Core Animation"
        summary += "\n壁纸解码 \(image.width)×\(image.height) · \(image.bitsPerComponent) bit · \(output)"
        return summary
    }

    private func cpu(_ port: host_t) -> String {
        let time = DispatchTime.now().uptimeNanoseconds
        if let previous, time - previous.time < 100_000_000 { return cpuSummary }
        var stats = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(port, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        let ticks = stats.cpu_ticks
        let loads = result == KERN_SUCCESS ? [ticks.0, ticks.1, ticks.2, ticks.3] : []
        var usage = rusage()
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1e6 }
        let app = getrusage(RUSAGE_SELF, &usage) == 0 ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil
        var parts = ["\(Self.cores)核 \(Self.processor)"]
        if let frequency = Self.frequency { parts.append(frequency) }
        if let previous {
            let delta = zip(loads, previous.ticks).map { UInt64($0 &- $1) }
            let total = delta.reduce(0, +)
            if total > 0 {
                let busy = total - delta[Int(CPU_STATE_IDLE)]
                lastHostUsage = (time, Int((100 * Double(busy) / Double(total)).rounded()))
            }
            // Mach briefly caches host statistics. Reuse only a recent valid
            // sample instead of showing a spurious 0% when counters repeat.
            if let lastHostUsage, time - lastHostUsage.time < 3_000_000_000 {
                parts.append("系统 \(lastHostUsage.percent)%")
            } else {
                parts.append("系统采样中")
            }
            if let app, let prior = previous.app {
                let capacity = Double(time - previous.time) * 1e-9 * Double(Self.cores)
                let percent = min(100, max(0, (app - prior) * 100 / capacity))
                parts.append("应用 \(Int(percent.rounded()))%")
            }
        } else { parts.append("采样中") }
        previous = (time, loads, app)
        // macOS exposes thermal pressure, not a public CPU temperature sensor.
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "正常"
        case .fair: "温热"
        case .serious: "严重"
        case .critical: "危急"
        @unknown default: "未知"
        }
        parts.append("热状态 " + thermal)
        cpuSummary = parts.joined(separator: " · ")
        return cpuSummary
    }

    private static func sysctlText(_ key: String) -> String? {
        var bytes = [UInt8](repeating: 0, count: 256)
        var size = bytes.count
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0, size > 1 else { return nil }
        return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func memory(_ port: host_t) -> String {
        let mb: UInt64 = 1_048_576
        var task = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: task) / MemoryLayout<integer_t>.stride)
        let taskResult = withUnsafeMutablePointer(to: &task) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        let app = taskResult == KERN_SUCCESS ? "应用 \(task.phys_footprint / mb) MB" : "应用 --"
        var vm = vm_statistics64_data_t()
        size = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(port, HOST_VM_INFO64, $0, &size)
            }
        }
        guard result == KERN_SUCCESS, Self.total > 0 else { return app }
        // Approximate reclaimable memory as free + inactive. Speculative pages are in free_count.
        let pages = UInt64(vm.free_count) + UInt64(vm.inactive_count)
        let available = min(Self.total, pages * UInt64(getpagesize()))
        let used = Self.total - available
        let percent = Int((Double(used) / Double(Self.total) * 100).rounded())
        return "系统 \(used / mb)/\(Self.total / mb) MB (\(percent)%) · 可用约 \(available / mb) MB · " + app
    }
}
