import CoreBridge
import Darwin
import Foundation
import QuickScreenKit

/// An endpoint is a numeric media socket, never a host name, URL or control
/// address. Scope IDs are numeric, just like Rust's SocketAddrV6 formatter.
private enum MediaRoute {
    static func transport(_ value: String?) -> String {
        ["udp": "UDP", "tcp_fallback": "TCP/TLS"][value ?? ""] ?? "未知"
    }

    private static func socket(_ raw: String?) -> String {
        guard let raw, raw.utf8.count <= 64, let colon = raw.lastIndex(of: ":") else { return "未知" }
        let port = raw[raw.index(after: colon)...]
        guard let number = UInt16(port), number != 0, String(number) == port else { return "未知" }
        let host = raw[..<colon]
        guard !host.utf8.contains(0) else { return "未知" }
        if host.first == "[", host.last == "]" {
            let parts = host.dropFirst().dropLast().split(separator: "%", omittingEmptySubsequences: false)
            guard parts.count == 1 || (parts.count == 2 && UInt32(parts[1]).map(String.init) == String(parts[1])) else {
                return "未知"
            }
            var v6 = in6_addr()
            guard inet_pton(AF_INET6, String(parts[0]), &v6) == 1,
                  withUnsafeBytes(of: v6, { $0.contains { $0 != 0 } }) else { return "未知" }
        } else {
            var v4 = in_addr()
            guard inet_pton(AF_INET, String(host), &v4) == 1, v4.s_addr != 0 else { return "未知" }
        }
        return raw
    }

    static func path(_ from: String?, _ to: String?, enabled: Bool) -> String {
        enabled ? " · \(socket(from)) → \(socket(to))" : ""
    }
}

/// Cumulative encoded payload counters, sampled on one monotonic clock.
/// Discard the baseline on channel disable or counter rollback.
private struct PayloadRate {
    private var previous: (bytes: UInt64, time: TimeInterval)?
    private(set) var kbps: Double?

    mutating func sample(_ bytes: UInt64?, now: TimeInterval) {
        guard let bytes else {
            previous = nil
            kbps = nil
            return
        }
        if let old = previous, bytes >= old.bytes, now >= old.time {
            let elapsed = now - old.time
            guard elapsed >= 0.75 else { return }
            kbps = Double(bytes - old.bytes) * 0.008 / elapsed
        } else {
            kbps = nil
        }
        previous = (bytes, now)
    }
}

struct ReceiverVideoMetrics {
    private var rate = PayloadRate()
    var mbps: Double? { rate.kbps.map { $0 / 1_000 } }

    mutating func sample(_ link: RustDirectReceiver.LinkStats?, now: TimeInterval) {
        rate.sample(link?.rx_video_bytes, now: now)
    }

    func lines(link: RustDirectReceiver.LinkStats?, showEndpoints: Bool,
               frameMbps: Double? = nil) -> (route: String, profile: String, bitrate: String) {
        let route = "视频 " + MediaRoute.transport(link?.transport)
            + MediaRoute.path(link?.video_sender, link?.video_receiver, enabled: showEndpoints)
        let tiers: [String:StreamQualityTier] = ["smooth": .smooth, "hd": .high, "original": .ultra]
        let tier = tiers[link?.video_quality ?? ""]?.displayTitle ?? "档位未知"
        let mode = ["abr":"ABR", "cbr":"CBR", "vbr":"VBR"][link?.video_bitrate_mode ?? ""] ?? "模式未知"
        func target(_ n: UInt32?) -> String {
            guard let n, n > 0 else { return "—" }
            return n % 1_000 == 0 ? "\(n / 1_000) Mbps" : "\(n) kbps"
        }
        let fps = link?.video_fps.flatMap { $0 > 0 ? "\($0) fps" : nil } ?? "帧率未知"
        let profile = "\(tier) · \(mode) · \(fps) | 目标 \(target(link?.video_target_kbps)) · 初始建议 \(target(link?.video_limit_kbps))"
        let actual = (mbps ?? frameMbps).map { String(format: "%.2f Mbps", $0) } ?? "—"
        return (route, profile, "实收 \(actual)")
    }
}

struct ReceiverAudioMetrics {
    private var rate = PayloadRate()
    var kbps: Double? { rate.kbps }

    mutating func sample(_ link: RustDirectReceiver.LinkStats?, now: TimeInterval) {
        rate.sample(link?.rx_audio_wire_bytes, now: now)
    }

    func lines(link: RustDirectReceiver.LinkStats?, playback p: DirectPlayback.Stats,
               showEndpoints: Bool = false) -> [String] {
        func number(_ value: UInt64?) -> String { value.map(String.init) ?? "—" }
        let channel = ["udp": "独立 UDP", "tls": "独立 TCP/TLS",
                       "shared": "共享 " + MediaRoute.transport(link?.transport)][link?.audio_transport ?? ""] ?? "未知"
        let path = MediaRoute.path(link?.audio_sender, link?.audio_receiver, enabled: showEndpoints)
        let codec = ["opus": "Opus · 受限 VBR", "pcm16": "PCM16 · CBR"][link?.audio_codec ?? ""] ?? "—"
        let sample = link?.audio_sample_rate.flatMap(DirectAudioQuality.init(rawValue:)).map {
            "\($0.rawValue / 1000) kHz" + ($0 == .khz32 ? " 等效" : "")
        } ?? "—"
        let target = link?.audio_target_kbps.flatMap { $0 > 0 ? "\($0) kbps" : nil } ?? "—"
        let rate = kbps.map { String(format: "%.0f kbps", $0) } ?? "—"
        let jitter = link?.audio_jitter_us.map { String(format: "%.1f ms", Double($0) / 1000) } ?? "—"
        let delay = link?.audio_decode_us.map { String(format: "%.2f ms", Double($0) / 1000) } ?? "—"
        let buffer = link?.audio_jitter_buffer_ms.map { "\($0) ms" } ?? "—"
        let latency = p.outputLatencyMs.map { "\($0) ms" } ?? "—"
        let catchup = String(format: "%.3f×", p.catchupRate)
        let localJitter = String(format: "%.1f ms", p.jitterMs)
        let skew = p.avSkewMs.map {
            $0 == 0 ? "声画对齐" : "画面\($0 > 0 ? "超前" : "滞后") \($0.magnitude) ms"
        } ?? "—"
        return [
            channel + path,
            "\(codec) · \(sample) | 目标 \(target) · 实收 \(rate) | 收 \(number(link?.rx_audio_wire_frames)) 帧",
            "抖动 \(jitter) | 网络缓冲 \(buffer) | 缺口 \(number(link?.audio_gaps)) · 迟到 \(number(link?.rx_audio_late)) · 乱序 \(number(link?.rx_audio_reordered)) · 补偿 \(number(link?.rx_audio_plc))",
            "耗时 \(delay) | 错误 \(number(link?.audio_decode_errors)) | 48 kHz 双声道 · 已渲染 \(p.renderedMs) ms",
            "\(p.state) · 缓冲 \(p.bufferedMs) ms · 目标 \(p.targetBufferMs) ms | 到包抖动 \(localJitter) | 输出 \(latency)",
            "欠载 \(p.underruns)（最近 \(p.lastUnderrunMs) ms）· 断点平滑 \(p.discontinuityJoins) · 重启 \(p.restarts) · 启动失败 \(p.startFailures) | \(catchup) · 累计加速 \(p.catchupMs) ms · 裁剪 \(p.audioTrimmedMs) ms",
            "\(skew) (估算) | 等待 \(p.waitingFrames) 帧 · 追赶丢帧 \(p.videoCatchupDrops)"
        ]
    }
}

/// One Direct or mirror stream. Measure local intervals on a single clock.
/// The sender PTS is only a correlation key, never an absolute arrival time.
struct ReceiverStreamMetrics {
    private var codec: VideoCodec?
    private var pending: [UInt32: UInt64] = [:]
    private var lastArrival: (UInt32, UInt64)?
    private var jitter: Double?
    private var lastDecode: Double?
    private var averageDecode: Double?
    private var stages: (queue: Double, processing: Double, main: Double)?
    private(set) var hardware: Bool?
    private(set) var hardwareRequestFailed = false
    private var keys = 0, dropped = 0, frames = 0, videoBytes = 0, audioBytes = 0
    var decodeFailures = 0, displayRefusals = 0
    private var audioRate = 0
    private var since = ProcessInfo.processInfo.systemUptime
    private var previousNacks: UInt64 = 0
    private var previousDrops = 0, previousOutput = 0
    private var rates = "接收 — / 渲染 — fps"
    private var videoMbps: Double?, audioKbps: Double?
    private var directAudio = ReceiverAudioMetrics()
    private var directVideo = ReceiverVideoMetrics()
    private var nackRate = 0, dropRate = 0

    mutating func video(_ bytes: Int, codec: VideoCodec, key: Bool, pts: UInt32) {
        let now = DispatchTime.now().uptimeNanoseconds
        self.codec = codec
        if pending.count >= 32 { pending.removeAll(keepingCapacity: true) }
        pending[pts] = now
        videoBytes += bytes
        frames += 1
        if key { keys += 1 }
        if let (oldPTS, oldTime) = lastArrival {
            let dt = pts &- oldPTS
            if dt > 0, dt < 1000 {
                let variation = abs(Double(now - oldTime) / 1e6 - Double(dt))
                jitter = (jitter ?? variation) * 0.9375 + variation / 16
            }
        }
        lastArrival = (pts, now)
    }

    mutating func audio(_ bytes: Int, rate: Int) {
        audioBytes += bytes
        audioRate = rate
    }

    mutating func drop(_ pts: UInt32? = nil) {
        if let pts { pending.removeValue(forKey: pts) }
        dropped += 1
    }

    mutating func decoded(_ pts: UInt32, time: DirectPlayback.DecodeTiming, hardware: Bool?) {
        self.hardware = hardware
        hardwareRequestFailed = time.hardwareRequestFailed
        let now = DispatchTime.now().uptimeNanoseconds
        guard let start = pending.removeValue(forKey: pts), start <= time.startedNS,
              time.startedNS <= time.finishedNS, time.finishedNS <= now else { return }
        func smooth(_ previous: Double?, _ ns: UInt64) -> Double {
            let ms = Double(ns) / 1e6
            return (previous ?? ms) * 0.9 + ms * 0.1
        }
        stages = (smooth(stages?.queue, time.startedNS - start),
                  smooth(stages?.processing, time.finishedNS - time.startedNS),
                  smooth(stages?.main, now - time.finishedNS))
        let delay = Double(time.finishedNS - start) / 1e6
        lastDecode = delay
        averageDecode = (averageDecode ?? delay) * 0.9 + delay * 0.1
    }

    private mutating func sample(output: Int, nacks: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - since
        guard dt >= 0.75 else { return }
        rates = String(format: "接收 %.1f / 渲染 %.1f fps", Double(frames)/dt, Double(output - previousOutput)/dt)
        videoMbps = Double(videoBytes) * 8e-6 / dt
        audioKbps = Double(audioBytes) * 0.008 / dt
        nackRate = Int((Double(nacks - min(previousNacks, nacks))/dt).rounded())
        dropRate = Int((Double(dropped - previousDrops)/dt).rounded())
        previousNacks = nacks
        previousDrops = dropped
        previousOutput = output
        frames = 0
        videoBytes = 0
        audioBytes = 0
        since = now
    }

    // Same latency, jitter, NACK and lost-frame thresholds as DiagnosticsHud.kt.
    private func quality(rtt: Double?, jitter: Double?) -> String {
        guard rtt != nil || jitter != nil || dropRate != 0 || nackRate != 0 else { return "—" }
        var score = 100
        if let t = rtt { score -= t > 80 ? 50 : t > 35 ? 28 : t > 15 ? 12 : 0 }
        if let j = jitter { score -= j > 25 ? 30 : j > 10 ? 15 : j > 4 ? 5 : 0 }
        score -= nackRate > 20 ? 35 : nackRate > 5 ? 18 : nackRate > 0 ? 6 : 0
        score -= dropRate > 10 ? 25 : dropRate > 2 ? 10 : 0
        return score >= 85 ? "优秀" : score >= 68 ? "良好" : score >= 45 ? "一般" : "较差"
    }

    @MainActor mutating func lines(direct: MacReceiver?, picture: CGSize?, output: Int,
                                   playback: DirectPlayback.Stats? = nil, catchup: Int = 0) -> [String] {
        let active = direct.map { $0.settings.debug && $0.connected && !$0.sending && !$0.reconnecting } ?? false
        let link = active ? direct?.linkStats() : nil
        let now = ProcessInfo.processInfo.systemUptime
        directVideo.sample(link, now: now)
        directAudio.sample(direct?.audioEnabled == true ? link : nil, now: now)
        sample(output: output, nacks: link?.nack_sent_packets ?? 0)
        let mode = ["mirror":"屏幕镜像", "extend":"扩展副屏", "app_window":"应用窗口"][direct?.mode ?? ""] ?? "连接中"
        let video = directVideo.lines(link: link, showEndpoints: active, frameMbps: videoMbps)
        // UxPlay delivers mirror video by TCP and RAOP audio via RTP/UDP.
        // The helper's IPC carries decoded PCM only, never wire byte counts.
        let mirror = codec == nil ? "AirPlay 音频" : "AirPlay 屏幕镜像 · 视频 TCP"
        let header = direct == nil ? mirror + (audioRate > 0 ? " · 音频 RTP/UDP" : "") : "QuickScreen Direct · \(mode)"
        let encoding = ["hardware":"硬编", "software":"软编"][link?.encoder ?? ""] ?? "硬软编未知"
        let format = (codec ?? direct?.codec).map { $0 == .h265 ? "H.265" : "H.264" } ?? "—"
        let w = picture.map { Int($0.width) } ?? direct?.width ?? 0
        let h = picture.map { Int($0.height) } ?? direct?.height ?? 0
        let dimensions = w > 0 && h > 0 ? "\(w)×\(h)" : "—"
        let audioOn = direct?.audioEnabled ?? (audioRate > 0)
        let audio = !audioOn ? "关闭" : direct != nil ? "开启" :
            String(format:"解码后 PCM %g kHz", Double(audioRate) / 1000) + (audioKbps.map { String(format:" (%.0f kbps)", $0) } ?? "")
        let bitrate = videoMbps.map { String(format: "%.2f Mbps", $0) } ?? "—"
        let throughput = (directVideo.mbps ?? videoMbps).map {
            String(format: "%.2f Mbps", $0 + (directAudio.kbps ?? 0) / 1000)
        } ?? "—"
        func ms(_ value: Double?) -> String { value.map { String(format:"%.1f ms", $0) } ?? "—" }
        let rtt = link?.rtt_ms
        let variation = link?.rtt_jitter_ms ?? jitter
        let jitterName = link?.rtt_jitter_ms != nil ? "抖动" : "帧抖动"
        let avcFallback = direct == nil && codec == .h264 && (max(w, h) > 3840 || min(w, h) > 2160)
            && (hardware == false || (hardware == nil && hardwareRequestFailed))
        let grade = avcFallback ? "硬解受限，建议 4K 或 Direct 5K" : quality(rtt: rtt, jitter: variation)
        let stats = link.map { "NACK \($0.nack_sent_packets) (+\(nackRate)/s) | PLI \($0.force_idr_count) | 接收 \($0.rx_packets) 包 | " } ?? ""
        var values = [
            header,
            "\(format) · \(encoding) \(dimensions) | \(rates) | 丢帧 \(dropped) | 音频 \(audio)",
            direct != nil ? video.route : (codec == nil ? "音频" : "实时单流 · \(format) \(dimensions)"),
            direct != nil ? "\(video.profile) · \(video.bitrate)" : (codec == nil ? "线上码率未知" : "视频实收 \(bitrate)"),
            "质量 \(grade) | RTT \(ms(rtt)) | \(jitterName) \(ms(variation)) | 解码延迟 \(ms(averageDecode)) (最近 \(ms(lastDecode)))",
            stats + "关键帧 \(keys) | 已渲染帧 \(output)"
        ]
        if direct == nil, let stages {
            values[5] += " | 排队 \(ms(stages.queue)) · 处理 \(ms(stages.processing)) · 主线程 \(ms(stages.main))"
            values[2] += " | 追赶 \(catchup) · 解码失败 \(decodeFailures) · 显示拒帧 \(displayRefusals)"
        }
        if direct?.audioEnabled == true, let playback {
            if directAudio.kbps != nil { values[3] += " | 音视频合计 " + throughput }
            values += directAudio.lines(link: link, playback: playback, showEndpoints: active)
        }
        return values
    }
}
