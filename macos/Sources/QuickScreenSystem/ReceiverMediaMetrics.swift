import AVFoundation

// Access log events are per playback interval. Sum across adaptive switches,
// but never turn an unknown value or a counter reset into a traffic spike.
struct MediaTransferWindow {
    struct Event {
        let bytes, requests, dropped, stalls: Int
    }
    struct Report {
        let bytes, requests, dropped, stalls, newDrops: Int?
        let bitsPerSecond: Double?
    }
    private var lastBytes: Int?
    private var lastDrops: Int?
    private var lastTime: Double?

    mutating func sample(_ events: [Event], at time: Double) -> Report {
        func total(_ key: KeyPath<Event,Int>) -> Int? {
            guard !events.isEmpty else { return nil }
            var count = 0
            for event in events {
                let value = event[keyPath: key]
                let (sum, overflow) = count.addingReportingOverflow(value)
                guard value >= 0, !overflow else { return nil }
                count = sum
            }
            return count
        }
        let bytes = total(\.bytes), drops = total(\.dropped)
        var throughput: Double?, delta: Int?
        if let bytes, let lastBytes, let lastTime, bytes >= lastBytes, time > lastTime {
            throughput = Double(bytes - lastBytes) * 8 / (time - lastTime)
        }
        if let drops, let lastDrops, drops >= lastDrops { delta = drops - lastDrops }
        lastTime = time
        lastBytes = bytes
        lastDrops = drops
        return Report(bytes: bytes, requests: total(\.requests), dropped: drops, stalls: total(\.stalls),
                      newDrops: delta, bitsPerSecond: throughput)
    }
}

/// Per-player-item measurements. Never retain an access-log event, media name,
/// playback-session identifier, URL, or server address in a diagnostics row.
@MainActor final class ReceiverMediaMetrics {
    private enum Codec: String, CaseIterable {
        case avc = "H.264", hevc = "H.265", vp9 = "VP9", av1 = "AV1", mp4 = "MPEG-4"

        init?(_ code: CMVideoCodecType) {
            switch code {
            case kCMVideoCodecType_H264, 0x61766333: self = .avc
            case kCMVideoCodecType_HEVC, 0x68657631: self = .hevc
            case kCMVideoCodecType_VP9: self = .vp9
            case kCMVideoCodecType_AV1: self = .av1
            case kCMVideoCodecType_MPEG4Video: self = .mp4
            default: return nil
            }
        }
    }

    private struct Rendition {
        let codec: Codec
        let size: CGSize
    }

    let startup = ReceiverStartupMetrics()
    private(set) var hls: Bool
    private var variants: [Rendition] = []
    private var played: [Codec:Int] = [:]
    private var sampledAt: TimeInterval?
    private var rows: [String] = []
    private struct State: Equatable {
        let size: CGSize
        let playing, buffering: Bool
        let speed: Float
        let selectedHeight: Int?
    }
    private var prior: State?
    private var formatTrack: AVAssetTrack?
    private var formatCodec: Codec?
    private var loadingFormat = false
    private var transfer = MediaTransferWindow()

    // Compare the display-link target with the frame selected by AVPlayerItemVideoOutput.
    // Both timestamps belong to the item timeline, not the phone or network clock.
    private var offsets = [Double]()
    var offsetMS: Double? { offsets.isEmpty ? nil : offsets.reduce(0, +) / Double(offsets.count) }
    var jitterMS: Double? {
        guard offsets.count > 1 else { return nil }
        let total = zip(offsets, offsets.dropFirst()).reduce(0.0) { $0 + abs($1.1 - $1.0) }
        return total / Double(offsets.count - 1)
    }

    func presented(target: Double, actual: Double) {
        let delta = (target - actual) * 1000
        guard delta.isFinite, abs(delta) < 1000 else { offsets.removeAll(); return }
        if offsets.count == 30 { offsets.removeFirst() }
        offsets.append(delta)
    }

    init(hls: Bool = false) {
        self.hls = hls
    }

    func setVariants(_ variants: [AVAssetVariant]) {
        prior = nil
        if !variants.isEmpty { hls = true }
        self.variants = variants.flatMap { variant -> [Rendition] in
            guard let attributes = variant.videoAttributes, Self.valid(attributes.presentationSize) else { return [] }
            return attributes.codecTypes.compactMap { code in
                Codec(code).map { Rendition(codec: $0, size: attributes.presentationSize) }
            }
        }
    }

    private static func valid(_ size: CGSize) -> Bool {
        (1...65535).contains(size.width) && (1...65535).contains(size.height)
    }

    private static func number(_ value: Double, suffix: String) -> String {
        guard value.isFinite && value >= 0 else { return "—" }
        return String(format: "%.1f", value) + suffix
    }

    // FCUP serves only the master on loopback. Segment hosts and protocol
    // can differ. Show the entry scheme only for a direct HTTP(S) asset.
    static func delivery(hls: Bool, helper: Bool, scheme: String?) -> String {
        if helper { return "HLS · FCUP 转交" }
        guard let entry = ["http":"HTTP", "https":"HTTPS"][scheme?.lowercased() ?? ""] else {
            return hls ? "HLS" : "协议未知"
        }
        return (hls ? "HLS · " : "") + "入口 " + entry
    }

    static func rateLine(advertised: Double?, video: Double?, audio: Double?,
                         current: Double?, bandwidth: Double?) -> String {
        func mbps(_ bits: Double?) -> String { number((bits ?? -1) / 1e6, suffix: " Mbps") }
        var fields = ["标称码率 " + mbps(advertised)]
        // AVPlayer reports the combined rate under averageVideoBitrate
        // when the two tracks are muxed. Only label split tracks explicitly.
        if let audio, audio.isFinite, audio > 0 {
            if let video, video.isFinite, video > 0 { fields.append("视频均值 " + mbps(video)) }
            fields.append(String(format: "音频均值 %.0f kbps", audio / 1000))
        } else if let video, video.isFinite, video > 0 {
            fields.append("媒体均值 " + mbps(video))
        }
        fields.append("实时拉流 " + mbps(current))
        fields.append("带宽 " + mbps(bandwidth))
        return fields.joined(separator: " | ")
    }

    static func quality(drops: Int?, buffering: Bool) -> String {
        if buffering { return "较差" }
        guard let drops else { return "—" }
        if drops > 10 { return "一般" }
        if drops > 2 { return "良好" }
        return "优秀"
    }

    // A resolution can appear in multiple codec families. Inspect only the
    // enabled track, never the first available rendition in the source list.
    private func inspect(_ track: AVAssetTrack?) {
        if track !== formatTrack {
            formatTrack = track
            formatCodec = nil
        }
        guard let track, !loadingFormat else { return }
        loadingFormat = true
        Task { [weak self] in
            let formats = try? await track.load(.formatDescriptions)
            guard let self else { return }
            loadingFormat = false
            guard formatTrack === track else { return }
            let types = Set((formats ?? []).map { CMFormatDescriptionGetMediaSubType($0) })
            let resolved = types.count == 1 ? types.first.flatMap(Codec.init) : nil
            if formatCodec != resolved {
                formatCodec = resolved
                prior = nil
            }
        }
    }

    func sample(item: AVPlayerItem, source: String, player: ReceiverPlayer) -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        let speed = player.rate, playing = player.isPlaying, buffering = player.isBuffering
        let size = item.presentationSize
        let snapshot = State(size: size, playing: playing, buffering: buffering, speed: speed, selectedHeight: player.selectedHeight)
        if let sampledAt, now - sampledAt < 1, snapshot == prior { return rows }
        prior = snapshot
        let buffer = player.bufferedSeconds
        let track = item.tracks.first { $0.isEnabled && $0.assetTrack?.mediaType == .video }
        let fps = track?.currentVideoFrameRate ?? -1
        inspect(track?.assetTrack)
        let state = buffering ? "缓冲中" : playing ? "播放中" : "已暂停"
        let protocolName = source == "AirPlay" ? "AirPlay 视频直投" : source == "DLNA" ? "DLNA 视频投屏" : "媒体播放"
        let dimensions = Self.valid(size) ? "\(Int(size.width))×\(Int(size.height))" : "—"
        let matches = Set(variants.filter { $0.size == size }.map(\.codec))
        let codec = formatCodec ?? (matches.count == 1 ? matches.first : nil)
        if let codec, fps > 0, !buffering, Self.valid(size) {
            played[codec] = max(played[codec] ?? 0, Int(size.height))
        }
        let ladder = Codec.allCases.compactMap { codec -> String? in
            let top = variants.filter({ $0.codec == codec }).map({ Int($0.size.height) }).max()
            guard top != nil || played[codec] != nil else { return nil }
            let actual = played[codec].map { "\($0)p" } ?? "—"
            let source = top.map { "\($0)p" } ?? "—"
            return "\(codec.rawValue) \(source)→\(actual)"
        }.joined(separator: " · ")
        let choice = player.selectedHeight.map {
            if !player.isFCUP { return "手动上限 \($0)p" }
            return size.height == CGFloat($0) ? "手动 \($0)p" : "正在切换至 \($0)p"
        } ?? "自动"
        let selectable = player.heights.map { "\($0)p" }.joined(separator: " / ")
        let tracks = [ladder.isEmpty ? "" : "源→实播 " + ladder, selectable, choice]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let offset = offsetMS.map { String(format: "%.1f ms", $0) } ?? "—"
        let jitter = Self.number(jitterMS ?? -1, suffix:" ms")
        let events = item.accessLog()?.events ?? []
        let current = events.last
        let log = transfer.sample(events.map {
            .init(bytes: Int($0.numberOfBytesTransferred), requests: $0.numberOfMediaRequests,
                  dropped: $0.numberOfDroppedVideoFrames, stalls: $0.numberOfStalls)
        }, at: now)
        let delivery = Self.delivery(hls: hls, helper: player.isFCUP, scheme: (item.asset as? AVURLAsset)?.url.scheme)
        let bitrate = Self.rateLine(advertised: current?.indicatedBitrate, video: current?.averageVideoBitrate,
                                    audio: current?.averageAudioBitrate, current: log.bitsPerSecond,
                                    bandwidth: current?.observedBitrate)
        let drops = log.dropped.map(String.init) ?? "—"
        let recent = log.newDrops.map { "+\($0)" } ?? "—"
        let quality = playing ? Self.quality(drops: log.newDrops, buffering: buffering) : "暂停"
        let received = Self.number(Double(log.bytes ?? -1) / 1e6, suffix: " MB")
        let requests = log.requests.map(String.init) ?? "—"
        let stalls = log.stalls.map(String.init) ?? "—"
        let startup = Self.number(events.first?.startupTime ?? -1, suffix: "s")
        let frames = Self.number(Double(fps), suffix: " fps")
        let buffered = Self.number(buffer, suffix: "s")
        let rate = String(format:"%g×",speed)
        sampledAt = now
        rows = [
            "\(protocolName) · \(delivery) · \(state)",
            "\(codec?.rawValue ?? "—") \(dimensions) \(rate) | 输出 \(frames) | 丢帧 \(recent) / 累计 \(drops) | 缓冲 \(buffered)",
            tracks,
            bitrate,
            "质量 \(quality) | RTT — | 帧抖动 \(jitter) | 帧处理偏移 \(offset)",
            "已收 \(received) | 请求 \(requests) | 停顿 \(stalls) | 起播 \(startup)"
        ]
        return rows
    }
}

@MainActor extension ReceiverPlayer {
    func mediaHUD(source: String) -> [String] {
        guard let item = player.currentItem else { return [] }
        return mediaMetrics.sample(item: item, source: source, player: self)
    }

    var startupHUD: String? {
        guard isActive, mediaMetrics.hls else { return nil }
        return mediaMetrics.startup.line(recoveries: recoveryCount)
    }
}
