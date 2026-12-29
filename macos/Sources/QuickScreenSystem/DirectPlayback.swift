import Accelerate
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuickScreenKit
import VideoToolbox

@MainActor
public final class DirectPlayback {
    public struct Stats: Sendable, Equatable {
        public internal(set) var state = "空闲"
        public internal(set) var bufferedMs = 0
        public internal(set) var outputLatencyMs: Int?
        public internal(set) var renderedMs = 0
        public internal(set) var underruns = 0
        public internal(set) var lastUnderrunMs = 0
        public internal(set) var discontinuityJoins = 0
        public internal(set) var restarts = 0
        public internal(set) var startFailures = 0
        /// Positive when the displayed video timestamp leads estimated audible audio.
        public internal(set) var avSkewMs: Int?
        public internal(set) var videoCatchupDrops = 0
        public internal(set) var audioTrimmedMs = 0
        public internal(set) var waitingFrames = 0
        public internal(set) var targetBufferMs = 40
        public internal(set) var catchupRate = 1.0
        public internal(set) var catchupMs = 0
        public internal(set) var jitterMs = 0.0
        public init() {}
    }

    public var playbackStats: Stats {
        var value = sound.stats
        value.waitingFrames = waiting.count
        value.avSkewMs = lastSkew
        value.videoCatchupDrops = videoCatchupDrops
        return value
    }
    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onNeedsKeyFrame: (() -> Void)?
    struct DecodeTiming: Sendable {
        let startedNS, finishedNS: UInt64
        let hardwareRequestFailed: Bool
    }
    var onDropped: ((UInt32) -> Void)?
    var onDecodeFailure: (() -> Void)?
    var onKeyDecodeFailure: (() -> Void)?
    var onDecoded: ((_ ptsMs: UInt32, _ timing: DecodeTiming, _ hardware: Bool?) -> Void)?
    private var pending = 0
    private var videoInputFull: Bool { pending >= 6 }

    // AirPlay has no Direct-style recovery request. Suspend its single pipe
    // reader while full, leaving the main actor free to deliver VT callbacks.
    func waitForInputSlot() async {
        let owner = decoder
        while videoInputFull, owner === decoder {
            do { try await Task.sleep(for: .milliseconds(1)) } catch { return }
        }
    }
    private var awaitingRecovery = false
    private var requestedAt: ContinuousClock.Instant?
    private var decoder = PictureDecoder()

    var onAudioChange: (() -> Void)?
    public var volume: Float = 1 {
        didSet {
            volume = volume.isFinite ? min(max(volume, 0), 1) : 0
            sound.setVolume(volume)
            if volume != oldValue { onAudioChange?() }
        }
    }
    public var muted: Bool = false {
        didSet {
            sound.setMuted(muted)
            if muted { clearPresentation(keepLatest: true) }
            if muted != oldValue { onAudioChange?() }
        }
    }
    private let sound: PlaybackAudio

    public init() { sound = PlaybackAudio() }

    /// Use a dedicated engine, e.g. an engine configured for offline rendering.
    public init(audioEngine: AVAudioEngine) {
        sound = PlaybackAudio(engine: audioEngine)
    }

    init(audioEngine: AVAudioEngine, packetClock: @escaping @Sendable () -> UInt64) {
        sound = PlaybackAudio(engine: audioEngine, packetClock: packetClock)
    }

    func directAudioSink() -> @Sendable (Data, UInt32) -> Void { sound.sink() }

    func disableDirectAudio() {
        sound.invalidate()
        clearPresentation(keepLatest: true)
    }

    public func audio(_ data: Data, ptsMs: UInt32) {
        sound.direct(data, ptsMs: ptsMs)
    }

    /// Signed interleaved PCM16 little-endian. AirPlay has its own clock.
    public func pcm(_ data: Data, sampleRate: Int, channels: Int) {
        sound.pcm(data, sampleRate: sampleRate, channels: channels)
    }

    public func video(_ data: Data, codec: VideoCodec, key: Bool, config: Bool, ptsMs: UInt32) {
        enqueue(data, codec: codec, key: key, config: config, ptsMs: ptsMs, limit: 4 * 1024 * 1024)
    }

    func mirrorVideo(_ data: Data, codec: VideoCodec, key: Bool, ptsMs: UInt32) {
        // AirPlay carries a whole access unit plus a 5-byte header over its bounded pipe.
        enqueue(data, codec: codec, key: key, config: false, ptsMs: ptsMs, limit: 16 * 1024 * 1024 - 5, mirror: true)
    }

    private func enqueue(_ data: Data, codec: VideoCodec, key: Bool, config: Bool, ptsMs: UInt32, limit: Int,
                         mirror: Bool = false) {
        // Limit retained compressed and decoded pictures even when the UI thread stalls.
        guard !videoInputFull, data.count <= limit else {
            awaitingRecovery = true
            if !config { onDropped?(ptsMs) }
            return requestRecovery()
        }
        if awaitingRecovery, !key, !config { onDropped?(ptsMs); return requestRecovery() }
        if key { awaitingRecovery = false }
        pending += 1
        let current = decoder
        current.queue.async { [weak self, weak current] in
            guard let current else { return }
            let started = DispatchTime.now().uptimeNanoseconds
            current.decode(data, codec: codec, key: key, config: config, ptsMs: ptsMs) { [weak self] picture in
                Task { @MainActor [weak self] in
                    guard let self, current === self.decoder else { return }
                    if let picture {
                        self.requestedAt = nil
                        self.onDecoded?(ptsMs, DecodeTiming(startedNS: started, finishedNS: picture.uptimeNS,
                                                          hardwareRequestFailed: picture.hardwareRequestFailed), picture.hardware)
                        if mirror { self.presentMirror(picture.pixel, pts: ptsMs) }
                        else { self.present(picture.pixel, pts: ptsMs) }
                    } else {
                        if key && !config { self.onKeyDecodeFailure?() }
                        if !config { self.onDecodeFailure?() }
                        if !config { self.onDropped?(ptsMs) }
                        self.requestRecovery()
                    }
                }
            }
            Task { @MainActor [weak self] in
                if let self, current === self.decoder { self.pending -= 1 }
            }
        }
    }

    private struct TimedPicture {
        let pixel: CVPixelBuffer
        let pts: UInt32
        let deadline: ContinuousClock.Instant
        let late: Bool
    }
    private(set) var videoCatchupDrops = 0
    private var lastSkew: Int?
    private var newestVideoPTS: UInt32?
    private var waiting = [TimedPicture]()
    private var wakeup: Task<Void, Never>?
    private var mirrorClock: (pts: UInt32, target: ContinuousClock.Instant)?

    // Mirror PCM has no paired timestamp. Advance on video PTS so timer
    // overshoot doesn't accumulate into a persistent backlog at 60 fps.
    private func presentMirror(_ pixel: CVPixelBuffer, pts: UInt32) {
        if waiting.count >= 5 { skip(waiting.removeFirst().pts) }
        waiting.append(.init(pixel: pixel, pts: pts, deadline: .now + .milliseconds(120), late: true))
        armMirror()
    }

    private func armMirror() {
        guard wakeup == nil, let first = waiting.first else { return }
        let now = ContinuousClock.now
        guard let last = mirrorClock else { return showNextMirror() }
        let delta = first.pts &- last.pts
        // Drain a burst at up to one frame per 60 Hz refresh. If the stream
        // pauses or restarts, let its first new picture through immediately.
        let normal = (1...100).contains(delta) ? min(50, Int(delta)) : 0
        let step = waiting.count >= 3 ? min(16, normal) : waiting.count == 2 ? min(24, normal) : normal
        let due = min(last.target + .milliseconds(step), first.deadline)
        guard due > now else { return showNextMirror(target: due) }
        wakeup = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.wakeup = nil
            self.showNextMirror(target: due)
        }
    }

    private func showNextMirror(target: ContinuousClock.Instant? = nil) {
        let now = ContinuousClock.now
        while waiting.count > 1, waiting[0].deadline <= now { skip(waiting.removeFirst().pts) }
        guard !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        // Limit correction to 6 ms. Rebase after stalls instead of draining
        // the whole queue in a single run-loop turn.
        mirrorClock = (next.pts, max(target ?? now, now - .milliseconds(6)))
        show(next.pixel, pts: next.pts)
        armMirror()
    }

    private func skip(_ pts: UInt32) {
        videoCatchupDrops += 1
        onDropped?(pts)
    }

    private func show(_ pixel: CVPixelBuffer, pts: UInt32) {
        lastSkew = sound.videoLead(pts)
        onFrame?(pixel)
    }

    /// Decode all reference pictures. Only skip presentation when a newer
    /// picture has actually decoded, so a static desktop never loses its tail.
    private func present(_ pixel: CVPixelBuffer, pts: UInt32) {
        guard let skew = sound.videoLead(pts) else {
            clearPresentation(keepLatest: false)
            show(pixel, pts: pts)
            return
        }
        if let last = newestVideoPTS, Int32(bitPattern: pts &- last) < 0 {
            skip(pts)
            return
        }
        let now = ContinuousClock.now
        if skew <= 4 {
            let old = waiting.first?.deadline
            clearPresentation(keepLatest: false)
            newestVideoPTS = pts
            if skew < -45 && pending > 1 {
                let limit = now + .milliseconds(10)
                waiting.append(.init(pixel: pixel, pts: pts, deadline: min(limit, old ?? limit), late: true))
                armPresentation()
            } else {
                show(pixel, pts: pts)
            }
            return
        }
        newestVideoPTS = pts
        // Preserve the earliest deadline and newest frame. Removing the head
        // at every arrival starves presentation when the audio delay is high.
        if waiting.count >= 6 {
            func span(_ i: Int) -> UInt32 { waiting[i + 1].pts &- waiting[i - 1].pts }
            let index = (1..<(waiting.count - 1)).min { span($0) < span($1) } ?? 1
            skip(waiting.remove(at: index).pts)
        }
        waiting.append(.init(pixel: pixel, pts: pts, deadline: now + .milliseconds(350), late: false))
        armPresentation()
    }

    private func armPresentation() {
        guard wakeup == nil, let first = waiting.first else { return }
        // The device may drain faster than wall time during pitch-preserving
        // catch-up. Recheck its rendered clock instead of freezing a deadline.
        let lead = min(20, max(0, sound.videoLead(first.pts) ?? 0))
        let deadline = first.late ? first.deadline : min(first.deadline, .now + .milliseconds(lead))
        wakeup = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, let first = self.waiting.first else { return }
            self.wakeup = nil
            let now = ContinuousClock.now
            func ready(_ frame: TimedPicture) -> Bool {
                frame.deadline <= now || (!frame.late && (self.sound.videoLead(frame.pts) ?? 0) <= 4)
            }
            guard ready(first) else { self.armPresentation(); return }
            var due = self.waiting.removeFirst()
            while let next = self.waiting.first, ready(next) {
                self.skip(due.pts)
                due = self.waiting.removeFirst()
            }
            self.show(due.pixel, pts: due.pts)
            self.armPresentation()
        }
    }

    private func clearPresentation(keepLatest: Bool) {
        wakeup?.cancel()
        wakeup = nil
        newestVideoPTS = nil
        mirrorClock = nil
        lastSkew = nil
        let latest = keepLatest ? waiting.popLast() : nil
        for entry in waiting { skip(entry.pts) }
        waiting.removeAll(keepingCapacity: true)
        if let latest { show(latest.pixel, pts: latest.pts) }
    }

    func finishDelayedFrames() {
        let current = decoder
        current.queue.async { [weak current] in current?.finishDelayedFrames() }
    }

    private func requestRecovery() {
        if let requestedAt, requestedAt.duration(to: .now) < .milliseconds(500) { return }
        requestedAt = .now
        onNeedsKeyFrame?()
    }

    public func stop() {
        clearPresentation(keepLatest: false)
        sound.invalidate()
        pending = 0
        videoCatchupDrops = 0
        awaitingRecovery = false
        requestedAt = nil
        decoder = PictureDecoder()
    }
}

/// Direct stereo at 48 kHz. Only the render thread accesses this history
/// until the source node stops. Never replay more than one packet, and never
/// insert synthetic samples into the media clock or the network counters.
private final class AudioGapBridge {
    static let packet = 480
    private static let ramp = 96  // 2 ms
    private static let span = packet + ramp
    private static let capacity = 2 * span
    private let history = UnsafeMutablePointer<Float>.allocate(capacity: 2 * capacity)
    private let fill = UnsafeMutablePointer<Float>.allocate(capacity: 2 * span)
    private let linear = UnsafeMutablePointer<Float>.allocate(capacity: 2 * capacity)
    private var cursor = 0, available = 0
    private var offset = 0, length = 0, attack = 0

    deinit { history.deallocate(); fill.deallocate(); linear.deallocate() }

    func reset() {
        cursor = 0
        available = 0
        offset = 0
        length = 0
        attack = 0
    }

    // Match both channels over an 8 ms window. Silence, uncorrelated
    // transients and a loud earlier section must never trigger a replay.
    private func matchingDelay() -> Int {
        let window = 384
        guard available >= Self.span + window else { return 0 }
        // Unwrap once per gap so the search uses contiguous vector operations.
        let start = (cursor + Self.capacity - available) % Self.capacity
        let first = min(available, Self.capacity - start)
        let size = vDSP_Length(window)
        var energy: Float = 0
        var norm: Float = 0
        for ch in 0..<2 {
            let src = history + ch * Self.capacity
            let dst = linear + ch * Self.capacity
            dst.update(from: src + start, count: first)
            if available > first { (dst + first).update(from: src, count: available - first) }
            var value: Float = 0
            vDSP_svesq(dst + available - Self.ramp, 1, &value, vDSP_Length(Self.ramp))
            energy += value
            vDSP_svesq(dst + available - window, 1, &value, size)
            norm += value
        }
        guard energy > 0.0002 else { return 0 }
        var delay = 0
        var best: Float = 0.06
        let ref = linear + available - window
        for lag in Self.span...(available - window) {
            var total = norm, error: Float = 0
            for ch in 0..<2 {
                let a = ref + ch * Self.capacity
                var value: Float = 0
                vDSP_distancesq(a, 1, a - lag, 1, &value, size)
                error += value
                vDSP_svesq(a - lag, 1, &value, size)
                total += value
            }
            if error < total * best { delay = lag; best = error / total }
        }
        guard delay > 0 else { return 0 }
        for ch in 0..<2 {
            let end = linear + ch * Self.capacity + available
            var peak: Float = 0, predicted: Float = 0
            vDSP_maxmgv(end - Self.ramp, 1, &peak, vDSP_Length(Self.ramp))
            vDSP_maxmgv(end - delay, 1, &predicted, vDSP_Length(Self.span))
            if predicted > peak * 1.5 + 0.001 { return 0 }
        }
        return delay
    }

    private func prepare() {
        let delay = matchingDelay()
        offset = 0
        length = delay == 0 ? Self.ramp : Self.span
        for ch in 0..<2 {
            let src = history + ch * Self.capacity
            let dst = fill + ch * Self.span
            let last = src[(cursor + Self.capacity - 1) % Self.capacity]
            let start = cursor + Self.capacity - delay
            let correction = delay == 0 ? 0 : last - src[(start - 1) % Self.capacity]
            for i in 0..<length {
                let decay = Float(min(Self.ramp, length - 1 - i)) / Float(Self.ramp)
                let join = Float(max(0, Self.ramp - i)) / Float(Self.ramp)
                let value = delay == 0 ? last : src[(start + i) % Self.capacity] + correction * join
                dst[i] = min(1, max(-1, value)) * decay
            }
        }
        available = 0
    }

    func process(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int,
                 padding: Int, take: Int) -> Bool {
        guard buffers.count == 2, buffers[0].mData != nil, buffers[1].mData != nil else {
            reset()
            return take == 0
        }
        let end = padding + take
        if take > 0 {
            let blend = min(attack, take)
            let keep = min(take, Self.capacity)
            let first = min(keep, Self.capacity - cursor)
            for ch in 0..<2 {
                guard let raw = buffers[ch].mData else { continue }
                let out = raw.assumingMemoryBound(to: Float.self)
                let tail = fill + ch * Self.span
                for i in 0..<blend {
                    let previous = offset + i < length ? tail[offset + i] : 0
                    let weight = Float(attack - i - 1) / Float(Self.ramp)
                    out[padding + i] += (previous - out[padding + i]) * weight
                }
                let dst = history + ch * Self.capacity
                (dst + cursor).update(from: out + end - keep, count: first)
                if first < keep { dst.update(from: out + end - keep + first, count: keep - first) }
            }
            cursor = (cursor + keep) % Self.capacity
            available = min(Self.capacity, available + keep)
            attack -= blend
            offset = attack == 0 ? length : min(length, offset + blend)
        }
        if end < frames && available > 0 {
            prepare()
            attack = Self.ramp
        }
        let extra = min(frames - end, length - offset)
        if extra > 0 {
            for ch in 0..<2 {
                guard let raw = buffers[ch].mData else { continue }
                (raw.assumingMemoryBound(to: Float.self) + end)
                    .update(from: fill + ch * Self.span + offset, count: extra)
            }
            offset += extra
        }
        return take == 0 && extra == 0
    }
}

/// A bounded, pull-driven PCM queue. Only this object crosses the HAL render
/// callback boundary. No UI dispatch, allocation or graph work in render().
private final class AudioFIFO: @unchecked Sendable {
    private let lock = NSLock()
    // 250 ms at the highest accepted format, interleaved stereo Int16.
    private static let maximum = 48_000
    private let samples = UnsafeMutablePointer<Int16>.allocate(capacity: maximum * 2)
    // Leave space before frame 0 for pitch-preserving reserve recovery.
    private static let history = 480
    private let work = UnsafeMutablePointer<Int16>.allocate(capacity: (maximum + history) * 2)
    // At most 1,440 correction + 144 search + 192 overlap, stereo.
    private let search = UnsafeMutablePointer<Float>.allocate(capacity: 2 * (1_440 + 144 + 192))
    private var scratch: UnsafeMutablePointer<Int16> { work + Self.history * 2 }
    private var head = 0, count = 0, lead = 0
    private var rate = 48_000, channels = 2
    private var volume: Float = 1
    private var metrics = DirectPlayback.Stats()
    private var rendered: UInt64 = 0, trimmed: UInt64 = 0
    private var newestEnd: UInt32?
    private var anchor: (pts: UInt32, time: UInt64)?
    private var lastRender: UInt64?
    private var arrivalSample: (time: UInt64, pts: UInt32)?
    private var stableFrames = 0, underrunPenalty = 0, consecutiveUnderruns = 0
    private var accelerated: UInt64 = 0
    private var spliceDebt = 0.0
    private var windowFrames = 0, windowPeak = 0
    private var rebuildingReserve = false
    private let bridge = AudioGapBridge()
    private var starvedFrames = 0

    func stalled(at now: UInt64) -> Bool {
        lock.withLock {
            guard let previous = lastRender, now > previous else { return false }
            return now - previous > 400_000_000
        }
    }

    deinit { samples.deallocate(); work.deallocate(); search.deallocate() }

    var snapshot: DirectPlayback.Stats {
        lock.withLock {
            var result = metrics
            result.bufferedMs = (lead + count) * 1_000 / rate
            result.renderedMs = Int(rendered * 1_000 / UInt64(rate))
            result.audioTrimmedMs = Int(trimmed * 1_000 / UInt64(rate))
            return result
        }
    }

    func videoLead(_ pts: UInt32) -> Int? {
        guard let current = lock.withLock({ anchor }) else { return nil }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - current.time) / 1_000_000
        guard elapsed < 350 else { return nil }
        let delta = Int(Int32(bitPattern: pts &- (current.pts &+ UInt32(elapsed))))
        return abs(delta) < 1_000 ? delta : nil
    }

    func setVolume(_ value: Float) { lock.withLock { volume = value } }

    func clear(muted: Bool, reset: Bool = false) {
        lock.withLock {
            if reset {
                metrics = .init()
                rendered = 0
                trimmed = 0
                accelerated = 0
            }
            head = 0
            count = 0
            lead = 0
            anchor = nil
            newestEnd = nil
            lastRender = nil
            arrivalSample = nil
            stableFrames = 0
            consecutiveUnderruns = 0
            underrunPenalty = 0
            spliceDebt = 0
            windowFrames = 0
            windowPeak = 0
            rebuildingReserve = false
            starvedFrames = 0
            bridge.reset()
            metrics.targetBufferMs = 40
            metrics.jitterMs = 0
            metrics.catchupRate = 1
            metrics.state = muted ? "静音" : "空闲"
            metrics.outputLatencyMs = nil
        }
    }

    func starting(rate: Int, channels: Int, restart: Bool) {
        lock.withLock {
            self.rate = rate
            self.channels = channels
            if restart { metrics.restarts += 1 }
            metrics.state = "启动中"
        }
    }

    func startFailed() {
        lock.withLock {
            metrics.startFailures += 1
            metrics.state = "重试中"
            anchor = nil
        }
    }

    func started(latency: Double) {
        lock.withLock {
            lastRender = DispatchTime.now().uptimeNanoseconds
            metrics.outputLatencyMs = latency.isFinite && latency >= 0 ? Int(min(latency * 1_000, 2_000)) : nil
            if metrics.state == "启动中" { metrics.state = "缓冲中" }
        }
    }

    private func updateTarget() {
        let jitterReserve = Int(ceil(max(0, metrics.jitterMs - 2) * 2))
        metrics.targetBufferMs = min(90, 40 + max(jitterReserve, underrunPenalty))
    }

    // Inter-arrival variation, measured before engine and dispatch queue work.
    // A sender pause or seek is not network jitter. PTS wraps every 49 days.
    private func observeArrival(_ time: UInt64, _ pts: UInt32) {
        defer { arrivalSample = (time, pts) }
        guard let last = arrivalSample, time >= last.time else { return }
        let interval = Int32(bitPattern: pts &- last.pts)
        guard (1...40).contains(interval) else { return }
        let elapsed = Double(time - last.time) / 1_000_000
        let variation = min(300, abs(elapsed - Double(interval)))
        metrics.jitterMs += (variation - metrics.jitterMs) / 16
        updateTarget()
    }

    func append(_ data: Data, pts: UInt32?, arrival: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        data.withUnsafeBytes { bytes in
            guard let src = bytes.baseAddress else { return }
            lock.withLock {
                let incoming = bytes.count / (channels * 2)
                // A short device starvation already has a bounded fill. Insert
                // startup silence again only after that reserve has expired.
                let resuming = metrics.state == "欠载"
                var prime = newestEnd == nil
                if resuming, let pts, let newestEnd {
                    let contiguous = Int32(bitPattern: pts &- newestEnd).magnitude <= 2
                    prime = !contiguous || starvedFrames > AudioGapBridge.packet || consecutiveUnderruns > 1
                }
                if let pts { observeArrival(arrival, pts) }
                if prime { lead = pts != nil ? rate * metrics.targetBufferMs / 1_000 : 0 }
                // Ordinary late bursts are drained by time compression. Bound
                // only extreme stalls (800 ms), retaining the live edge.
                let capacity = pts != nil ? rate * 800 / 1_000 : rate / 4
                if count + incoming > capacity {
                    let target = pts != nil ? rate * 100 / 1_000 : capacity
                    let discard = min(count, count + incoming - target)
                    head = (head + discard) % Self.maximum
                    count -= discard
                    trimmed += UInt64(discard)
                }
                let tail = (head + count) % Self.maximum
                let first = min(Self.maximum - tail, incoming)
                let stride = channels * 2
                memcpy(samples + tail * channels, src, first * stride)
                if first < incoming { memcpy(samples, src + first * stride, (incoming - first) * stride) }
                if let pts, let newestEnd, !resuming,
                   Int32(bitPattern: pts &- newestEnd).magnitude >= 5 {
                    // A capture or delivery gap can leave adjacent packets
                    // with unrelated phases even when the device never ran dry.
                    joinDiscontinuity(at: tail, incoming: incoming)
                }
                count += incoming
                if let pts {
                    newestEnd = pts &+ UInt32(incoming * 1_000 / rate)
                    if prime {
                        anchor = (pts &- UInt32(lead * 1_000 / rate + (metrics.outputLatencyMs ?? 0)), now)
                    }
                }
                if (prime || resuming) && count == incoming { metrics.state = "缓冲中" }
            }
        }
    }

    // Preserve the frame count and PTS. Only smooth an actual step, never
    // a normally timed transient, and use one envelope for both channels.
    private func joinDiscontinuity(at tail: Int, incoming: Int) {
        let prior = (tail + Self.maximum - 1) % Self.maximum
        let deltaL = Int(samples[tail * 2]) - Int(samples[prior * 2])
        let deltaR = Int(samples[tail * 2 + 1]) - Int(samples[prior * 2 + 1])
        guard max(abs(deltaL), abs(deltaR)) > 1024 else { return }
        metrics.discontinuityJoins += 1
        let length = min(incoming, 96)
        for i in 0..<length {
            let index = (tail + i) % Self.maximum
            for ch in 0..<2 {
                let from = Int(samples[prior * 2 + ch])
                let to = Int(samples[index * 2 + ch])
                samples[index * 2 + ch] = Int16(from + (to - from) * (i + 1) / length)
            }
        }
    }

    /// Hysteresis avoids chasing the normal 10 ms packet cadence. Accumulate
    /// fractional tempo corrections, then blend a waveform-matched overlap.
    private func planSplice(take: Int, frames: Int) -> Int {
        guard newestEnd != nil else { return 0 }
        if take < frames {
            metrics.catchupRate = 1
            spliceDebt = 0
            rebuildingReserve = false
            windowFrames = 0
            windowPeak = 0
            return 0
        }
        // Use the high-water mark over ten packets. Reacting to every short
        // render pull would oscillate when one packet spans multiple callbacks.
        windowFrames += take
        windowPeak = max(windowPeak, count)
        if windowFrames >= rate / 10 {
            let margin = windowPeak * 1_000 / rate - metrics.targetBufferMs
            rebuildingReserve = margin < (rebuildingReserve ? 4 : -12)
            windowFrames = 0
            windowPeak = 0
        }
        let excess = (count - take) * 1_000 / rate - metrics.targetBufferMs
        let oldRate = metrics.catchupRate
        if excess > (oldRate > 1 ? 6 : 22) {
            rebuildingReserve = false
            metrics.catchupRate = excess > 100 ? 1.20 : (excess > 40 ? 1.08 : 1.03)
            accelerated += UInt64(take)
            metrics.catchupMs = Int(accelerated * 1_000 / UInt64(rate))
        } else if rebuildingReserve {
            metrics.catchupRate = 0.97
        } else {
            metrics.catchupRate = 1
            spliceDebt = 0
            return 0
        }
        if (oldRate < 1) != (metrics.catchupRate < 1) { spliceDebt = 0 }
        spliceDebt += Double(take) * (metrics.catchupRate - 1)
        if spliceDebt <= -192 { return max(Int(spliceDebt), -Self.history + 144) }
        return spliceDebt >= 192 ? min(Int(spliceDebt), 1_440, count - take) : 0
    }

    /// A short WSOLA splice at 48 kHz. Use the same offset for both channels
    /// even if they have opposite polarity. A coarse scan followed by local
    /// refinement bounds the cost regardless of backlog. No rate resampling.
    private func bestOverlap(wanted: Int, limit: Int, length: Int) -> Int {
        let low = wanted < 0 ? wanted - 144 : max(1, wanted - 144)
        var best = wanted
        var cost = Float.infinity
        let start = min(low, 0) * 2
        let end = (max(0, limit) + length) * 2
        vDSP_vflt16(scratch + start, 1, search, 1, vDSP_Length(end - start))
        let ref = search - start
        let n = vDSP_Length(length * 2)
        var referenceEnergy: Float = 0
        vDSP_svesq(ref, 1, &referenceEnergy, n)
        func evaluate(_ shift: Int) {
            let candidate = ref + shift * 2
            var error: Float = 0, energy: Float = 0
            vDSP_distancesq(ref, 1, candidate, 1, &error, n)
            vDSP_svesq(candidate, 1, &energy, n)
            let value = error / (1 + referenceEnergy + energy) + 0.000001 * Float(abs(shift - wanted))
            if value < cost { cost = value; best = shift }
        }
        var shift = low
        while shift <= limit { evaluate(shift); shift += 4 }
        for candidate in max(low, best - 3)...min(limit, best + 3) { evaluate(candidate) }
        return best
    }

    func render(_ frames: Int, _ buffers: UnsafeMutableAudioBufferListPointer, manual: Bool) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        // Waveform search and conversion stay outside the writer lock.
        lock.lock()
        let padding = min(lead, frames)
        lead -= padding
        let take = min(count, frames - padding)
        let wanted = planSplice(take: take, frames: frames)
        let lookahead = wanted > 0 ? min(wanted + 144, count - take) : 0
        let history = wanted < 0 ? Self.history : 0
        let copy = take + lookahead + history
        let start = (head + Self.maximum - history) % Self.maximum
        let first = min(Self.maximum - start, copy)
        let ch = channels
        let direct = newestEnd != nil
        let scale = volume / 32_768
        if take > 0 {
            let base = scratch - history * ch
            memcpy(base, samples + start * ch, first * ch * 2)
            if first < copy { memcpy(base + first * ch, samples, (copy - first) * ch * 2) }
            head = (head + take) % Self.maximum
            count -= take
            rendered += UInt64(take)
            metrics.state = "播放中"
            if newestEnd != nil {
                stableFrames += take
                if stableFrames >= rate {
                    stableFrames -= rate
                    consecutiveUnderruns = 0
                    underrunPenalty = max(0, underrunPenalty - 10)
                    updateTarget()
                }
            }
        }
        if let newestEnd, padding + take > 0 {
            // A cold graph may take longer to start than the preroll itself.
            // Re-anchor even on pulls that consume only startup silence.
            let ahead = count + lead + (manual ? 0 : take + padding)
            let delay = ahead * 1_000 / rate + (metrics.outputLatencyMs ?? 0)
            anchor = (newestEnd &- UInt32(delay), now)
        }
        if take > 0 { starvedFrames = 0 }
        let starved = padding + take < frames && (newestEnd != nil || rendered != 0)
        if starved {
            starvedFrames += frames - padding - take
            metrics.lastUnderrunMs = (starvedFrames * 1_000 + rate - 1) / rate
        }
        if starved, metrics.state != "欠载" {
            metrics.underruns += 1
            metrics.state = "欠载"
            stableFrames = 0
            consecutiveUnderruns += 1
            if newestEnd != nil && consecutiveUnderruns > 1 {
                underrunPenalty = min(30, underrunPenalty + 10)
                updateTarget()
            }
        }
        lastRender = now
        let expected = head
        lock.unlock()

        var skip = 0
        let overlap = min(192, take)
        if wanted != 0 {
            let limit = wanted > 0 ? lookahead : wanted + 144
            let shift = bestOverlap(wanted: wanted, limit: limit, length: overlap)
            lock.lock()
            // The producer may have hit the emergency bound during search.
            if head == expected, count >= shift {
                skip = shift
                head = (head + Self.maximum + skip) % Self.maximum
                count -= skip
                spliceDebt -= Double(skip)
                if manual, let old = anchor { anchor = (old.pts &+ UInt32(truncatingIfNeeded: skip * 1_000 / rate), old.time) }
            }
            lock.unlock()
        }
        for channel in buffers.indices {
            guard let data = buffers[channel].mData else { continue }
            let output = data.assumingMemoryBound(to: Float.self)
            output.update(repeating: 0, count: frames)
            guard channel < ch else { continue }
            let blend = skip != 0 ? overlap : 0
            for i in 0..<blend {
                let a = Float(scratch[i * ch + channel])
                let b = Float(scratch[(i + skip) * ch + channel])
                output[padding + i] = (a + (b - a) * Float(i) / Float(blend)) * scale
            }
            for i in blend..<take { output[padding + i] = Float(scratch[(i + skip) * ch + channel]) * scale }
        }
        guard direct else { return take == 0 }
        return bridge.process(buffers, frames: frames, padding: padding, take: take)
    }
}

/// Engine configuration and session tickets are serial. The render callback
/// never synchronizes with this queue, including during device changes.
private final class PlaybackAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.quickscreen.direct.audio", qos: .userInteractive)
    private let fifo = AudioFIFO()
    private var ticket: UInt64 = 0
    private var muted = false
    private var engine: AVAudioEngine?
    private var source: AVAudioSourceNode?
    private var format: AVAudioFormat?
    private var isDirect = false
    private let injectedEngine: AVAudioEngine?
    private var configurationObserver: NSObjectProtocol?
    private var routeDirty = false
    private var graphGeneration: UInt64 = 0
    private var retryAt: UInt64 = 0

    private let packetClock: @Sendable () -> UInt64

    init(engine: AVAudioEngine? = nil,
         packetClock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        injectedEngine = engine
        self.packetClock = packetClock
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    var stats: DirectPlayback.Stats { fifo.snapshot }
    func videoLead(_ pts: UInt32) -> Int? { fifo.videoLead(pts) }
    func setVolume(_ value: Float) { fifo.setVolume(value) }

    func setMuted(_ value: Bool) {
        queue.sync {
            guard value != muted else { return }
            muted = value
            stop()
        }
    }

    func invalidate() {
        queue.sync {
            ticket &+= 1
            stop(reset: true)
        }
    }

    func sink() -> @Sendable (Data, UInt32) -> Void {
        let current = queue.sync { ticket }
        return { [weak self] data, pts in self?.direct(data, ptsMs: pts, owner: current) }
    }

    func direct(_ data: Data, ptsMs: UInt32, owner: UInt64? = nil) {
        let arrival = packetClock()
        queue.sync {
            guard owner == nil || owner == ticket else { return }
            schedulePCM(data, sampleRate: 48_000, channels: 2, pts: ptsMs, arrival: arrival)
        }
    }

    func pcm(_ data: Data, sampleRate: Int, channels: Int) {
        queue.sync { schedulePCM(data, sampleRate: sampleRate, channels: channels, pts: nil) }
    }

    private func schedulePCM(_ data: Data, sampleRate: Int, channels: Int, pts: UInt32?, arrival: UInt64 = 0) {
        guard !muted, (8_000...192_000).contains(sampleRate), (1...2).contains(channels),
              !data.isEmpty, data.count % (channels * 2) == 0, data.count <= sampleRate * channels / 2 else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= retryAt else { return }
        if !routeDirty, let engine, engine.isRunning, format?.sampleRate == Double(sampleRate),
           (engine.isInManualRenderingMode || !fifo.stalled(at: now)),
           format?.channelCount == AVAudioChannelCount(channels), isDirect == (pts != nil) {
            fifo.append(data, pts: pts, arrival: arrival)
            return
        }
        let restart = engine != nil
        stop()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(channels)) else { return }
        let engine = injectedEngine ?? AVAudioEngine()
        self.engine = engine
        self.format = format
        isDirect = pts != nil
        let manual = engine.isInManualRenderingMode
        fifo.starting(rate: sampleRate, channels: channels, restart: restart)
        if !manual {
            let device = engine.outputNode.outputFormat(forBus: 0)
            guard device.sampleRate > 0, device.channelCount > 0 else {
                failedStart()
                return
            }
        }
        let node = AVAudioSourceNode(format: format) { [fifo] silence, _, frames, buffers in
            silence.pointee = ObjCBool(fifo.render(Int(frames), UnsafeMutableAudioBufferListPointer(buffers), manual: manual))
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        fifo.append(data, pts: pts, arrival: arrival)
        do {
            try engine.start()
            fifo.started(latency: manual ? 0 : max(node.outputPresentationLatency, engine.outputNode.presentationLatency))
            let generation = graphGeneration
            // Apple's notification can be delivered on an engine thread.
            // Never tear down the graph while handling that notification.
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, generation == self.graphGeneration else { return }
                    self.routeDirty = true
                }
            }
        } catch {
            failedStart()
        }
    }

    private func failedStart() {
        fifo.startFailed()
        retryAt = DispatchTime.now().uptimeNanoseconds + 200_000_000
    }

    private func stop(reset: Bool = false) {
        graphGeneration &+= 1
        routeDirty = false
        retryAt = 0
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine?.stop()
        if let source { engine?.detach(source) }
        source = nil
        engine = nil
        format = nil
        fifo.clear(muted: muted, reset: reset)
    }
}

// Published buffers are retained, never mutated. The decompression session is queue-confined.
private struct Picture: @unchecked Sendable {
    let pixel: CVPixelBuffer
    let hardware: Bool?
    let hardwareRequestFailed: Bool
    let uptimeNS = DispatchTime.now().uptimeNanoseconds
}

private final class PictureDecoder: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.quickscreen.direct.decoder", qos: .userInteractive)
    private var session: VTDecompressionSession?
    private var hardware: Bool?
    private var hardwareRequestFailed = false
    private var format: CMVideoFormatDescription?
    private var codec: VideoCodec?
    private var parameters = [UInt8: Data]()

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func decode(_ data: Data, codec: VideoCodec, key: Bool, config: Bool, ptsMs: UInt32,
                output: @escaping @Sendable (Picture?) -> Void) {
        let hevc = codec == .h265
        let required: [UInt8] = hevc ? [32, 33, 34] : [7, 8]
        if self.codec != codec {
            self.codec = codec
            parameters.removeAll()
            invalidate()
        }
        var units = [Data]()
        var hasPicture = false
        var randomAccess = key
        for unit in Self.annexB(data) {
            guard let header = unit.first, unit.count >= (hevc ? 3 : 2) else { continue }
            let type = hevc ? (header >> 1) & 63 : header & 31
            if required.contains(type) {
                if parameters[type] != unit {
                    parameters[type] = unit
                    invalidate()
                }
            } else {
                if hevc ? type <= 31 : (1...5).contains(type) { hasPicture = true }
                if hevc ? (16...21).contains(type) : type == 5 { randomAccess = true }
                units.append(unit)
            }
        }
        guard hasPicture else {
            if !config { output(nil) }
            return
        }
        if format == nil {
            let sets = required.compactMap { parameters[$0] }
            guard sets.count == required.count else { return output(nil) }
            format = hevc ? try? CMVideoFormatDescription(hevcParameterSets: sets)
                          : try? CMVideoFormatDescription(h264ParameterSets: sets)
        }
        guard let format else { return output(nil) }
        if session == nil {
            guard randomAccess else { return output(nil) }
            let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                         kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            func create(_ spec: CFDictionary?) -> Bool {
                VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                             decoderSpecification: spec, imageBufferAttributes: attrs,
                                             outputCallback: nil, decompressionSessionOut: &session) == noErr
            }
            // A codec-wide capability check cannot tell if this particular 5K
            // stream runs in hardware. Probe once per format and keep VT fallback.
            let size = CMVideoFormatDescriptionGetDimensions(format)
            if max(size.width, size.height) > 3840 || min(size.width, size.height) > 2160 {
                let required = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
                hardwareRequestFailed = !create(required)
                if !hardwareRequestFailed { hardware = true }
            }
            guard session != nil || create(nil) else { return output(nil) }
            var value: Unmanaged<CFBoolean>?
            if let session, VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                                  allocator: kCFAllocatorDefault, valueOut: &value) == noErr,
               let flag = value?.takeRetainedValue() {
                hardware = CFBooleanGetValue(flag)
            }
        }
        guard let session, let sample = Self.sample(units, format: format, ptsMs: ptsMs) else { return output(nil) }
        let acceleration = hardware
        let fallback = hardwareRequestFailed
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image {
                output(Picture(pixel: image, hardware: acceleration, hardwareRequestFailed: fallback))
            }
            else { output(nil) }
        }
        if status != noErr {
            invalidate()
            output(nil)
        }
    }

    private static func annexB(_ data: Data) -> [Data] {
        let prefix = Data([0, 0, 1])
        var units = [Data]()
        var cursor = data.startIndex
        while let next = data.range(of: prefix, in: cursor..<data.endIndex) {
            guard units.count < 2048 else { return [] }
            if cursor != data.startIndex {
                let end = next.lowerBound > cursor && data[next.lowerBound - 1] == 0 ? next.lowerBound - 1 : next.lowerBound
                if end > cursor { units.append(data[cursor..<end]) }
            }
            cursor = next.upperBound
        }
        if cursor != data.startIndex && cursor < data.endIndex { units.append(data[cursor...]) }
        return units
    }

    func finishDelayedFrames() {
        if let session { VTDecompressionSessionFinishDelayedFrames(session) }
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        hardware = nil
        hardwareRequestFailed = false
        format = nil
    }

    private static func sample(_ units: [Data], format: CMVideoFormatDescription, ptsMs: UInt32) -> CMSampleBuffer? {
        var size = units.reduce(0) { $0 + $1.count + 4 }
        var block: CMBlockBuffer?
        guard size > 0, CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: size, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: size, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        var offset = 0
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            guard CMBlockBufferReplaceDataBytes(with: &length, blockBuffer: block, offsetIntoDestination: offset, dataLength: 4) == noErr,
                  unit.withUnsafeBytes({ bytes in
                      CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block,
                                                    offsetIntoDestination: offset + 4, dataLength: bytes.count)
                  }) == noErr else { return nil }
            offset += 4 + unit.count
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(ptsMs), timescale: 1000),
                                        decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }
}
