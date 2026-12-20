import Foundation

/// Identifies an active `(connectOperationID, captureGeneration)` capture pipeline
/// so stale callbacks or queued media frames/packets from superseded pipelines are dropped.
public struct ActiveCaptureToken: Sendable, Equatable {
    public let opID: UInt64
    public let generation: UInt64

    public init(opID: UInt64, generation: UInt64) {
        self.opID = opID
        self.generation = generation
    }
}

/// Thread-safe holder for the currently authorized `ActiveCaptureToken`.
public final class ActiveCaptureTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var currentToken: ActiveCaptureToken?

    public init(_ initial: ActiveCaptureToken? = nil) {
        self.currentToken = initial
    }

    public func get() -> ActiveCaptureToken? {
        lock.withLock { currentToken }
    }

    public func set(_ token: ActiveCaptureToken?) {
        lock.withLock { currentToken = token }
    }

    public func matches(_ token: ActiveCaptureToken) -> Bool {
        lock.withLock { currentToken == token }
    }
}

/// Bounded, strictly-ordered media send queue preventing unbounded unstructured `Task`
/// spawning under network backpressure.
///
/// Capacities:
/// - Video: max 8 frames (discards broken reference chains on overflow and requests `FORCE_IDR`)
/// - Audio: max 32 packets (drops oldest packet when full)
public final class MediaSendQueue: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public let droppedVideoFrames: Int
        public let droppedAudioPackets: Int
    }

    private enum QueueItem: Sendable {
        case video(EncodedVideoFrame, ActiveCaptureToken?)
        case audio(EncodedAudioPacket, ActiveCaptureToken?)
    }

    public let maxVideoFrames: Int
    public let maxAudioPackets: Int

    private let transport: any CastTransporting
    private let activeTokenBox: ActiveCaptureTokenBox?
    private let onVideoFrameDropped: @Sendable () -> Void

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var videoQueue: [(frame: EncodedVideoFrame, token: ActiveCaptureToken?)] = []
    private var audioQueue: [(packet: EncodedAudioPacket, token: ActiveCaptureToken?)] = []
    private var isDraining = false
    private var drainTask: Task<Void, Never>?
    private var droppedVideoFrames = 0
    private var droppedAudioPackets = 0
    private var isClosed = false
    private var waitingForKeyframeSince: UInt64?

    public var videoBacklogged: Bool {
        lock.withLock {
            let now = DispatchTime.now().uptimeNanoseconds
            var pictures = 0
            for item in videoQueue where !item.frame.isCodecConfig {
                pictures += 1
                let at = item.frame.timing.encodedNs
                if pictures >= 2 || (at != 0 && now - min(at, now) >= 80_000_000) { return true }
            }
            return false
        }
    }

    public init(
        transport: any CastTransporting,
        maxVideoFrames: Int = 8,
        maxAudioPackets: Int = 32,
        activeTokenBox: ActiveCaptureTokenBox? = nil,
        onVideoFrameDropped: @escaping @Sendable () -> Void = {}
    ) {
        self.transport = transport
        self.maxVideoFrames = max(1, maxVideoFrames)
        self.maxAudioPackets = max(1, maxAudioPackets)
        self.activeTokenBox = activeTokenBox
        self.onVideoFrameDropped = onVideoFrameDropped
    }

    public var stats: Stats {
        lock.withLock {
            Stats(droppedVideoFrames: droppedVideoFrames, droppedAudioPackets: droppedAudioPackets)
        }
    }

    public func enqueueVideo(_ frame: EncodedVideoFrame, token: ActiveCaptureToken? = nil) {
        if let token, let activeTokenBox, !activeTokenBox.matches(token) {
            return
        }

        var didDrop = false
        var shouldStartDrain = false
        var activeGen: UInt64 = 0

        lock.withLock {
            guard !isClosed else { return }
            if videoQueue.count >= maxVideoFrames {
                // Once a reference is lost, dependent pictures cannot be decoded.
                let count = videoQueue.count
                let config = videoQueue.last {
                    $0.frame.isCodecConfig && $0.token == token && $0.frame.codec == frame.codec
                }
                videoQueue.removeAll(keepingCapacity: true)
                if !frame.isCodecConfig, let config { videoQueue.append(config) }
                droppedVideoFrames += count - videoQueue.count
                if !frame.isKeyFrame && waitingForKeyframeSince == nil {
                    waitingForKeyframeSince = DispatchTime.now().uptimeNanoseconds
                    didDrop = true
                }
            }
            if !frame.isCodecConfig {
                if frame.isKeyFrame {
                    waitingForKeyframeSince = nil
                } else if let last = waitingForKeyframeSince {
                    droppedVideoFrames += 1
                    let now = DispatchTime.now().uptimeNanoseconds
                    if now - last >= 500_000_000 {
                        waitingForKeyframeSince = now
                        didDrop = true
                    }
                    return
                }
            }
            var stamped = frame
            stamped.timing.queueDrops = UInt64(droppedVideoFrames)
            videoQueue.append((stamped, token))
            if !isDraining {
                isDraining = true
                shouldStartDrain = true
                activeGen = generation
            }
        }

        if didDrop {
            onVideoFrameDropped()
        }
        if shouldStartDrain {
            startDrainLoop(generation: activeGen)
        }
    }

    public func enqueueAudio(_ packet: EncodedAudioPacket, token: ActiveCaptureToken? = nil) {
        if let token, let activeTokenBox, !activeTokenBox.matches(token) {
            return
        }

        var shouldStartDrain = false
        var activeGen: UInt64 = 0

        lock.withLock {
            guard !isClosed else { return }
            if audioQueue.count >= maxAudioPackets {
                audioQueue.removeFirst()
                droppedAudioPackets += 1
            }
            audioQueue.append((packet, token))
            if !isDraining {
                isDraining = true
                shouldStartDrain = true
                activeGen = generation
            }
        }

        if shouldStartDrain {
            startDrainLoop(generation: activeGen)
        }
    }

    /// Flushes all pending audio packets immediately without dropping queued video frames.
    public func clearPendingAudio() {
        lock.withLock {
            audioQueue.removeAll(keepingCapacity: true)
        }
    }

    /// Flushes all pending frames/packets and advances generation so in-flight items are discarded.
    public func reset(resetStats: Bool = false) {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            generation &+= 1
            waitingForKeyframeSince = nil
            videoQueue.removeAll(keepingCapacity: true)
            audioQueue.removeAll(keepingCapacity: true)
            isDraining = false
            isClosed = false
            if resetStats {
                droppedVideoFrames = 0
                droppedAudioPackets = 0
            }
            let prev = drainTask
            drainTask = nil
            return prev
        }
        taskToCancel?.cancel()
    }

    /// Permanently closes the queue and cancels any active drain task.
    public func close() {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            generation &+= 1
            waitingForKeyframeSince = nil
            isClosed = true
            videoQueue.removeAll()
            audioQueue.removeAll()
            isDraining = false
            let prev = drainTask
            drainTask = nil
            return prev
        }
        taskToCancel?.cancel()
    }

    private func startDrainLoop(generation expectedGen: UInt64) {
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let nextItem: QueueItem? = self.lock.withLock {
                    guard self.generation == expectedGen, !self.isClosed else { return nil }
                    // Prioritize audio packets (small, latency sensitive) while keeping FIFO per stream
                    if !self.audioQueue.isEmpty {
                        let entry = self.audioQueue.removeFirst()
                        return .audio(entry.packet, entry.token)
                    }
                    if !self.videoQueue.isEmpty {
                        let entry = self.videoQueue.removeFirst()
                        return .video(entry.frame, entry.token)
                    }
                    self.isDraining = false
                    self.drainTask = nil
                    return nil
                }

                guard let item = nextItem else { return }
                switch item {
                case .video(let frame, let token):
                    if let token, let box = self.activeTokenBox, !box.matches(token) {
                        continue
                    }
                    await self.transport.sendVideoFrame(frame)
                case .audio(let packet, let token):
                    if let token, let box = self.activeTokenBox, !box.matches(token) {
                        continue
                    }
                    await self.transport.sendAudioPacket(packet)
                }
            }
        }

        lock.withLock {
            if generation == expectedGen && isDraining {
                drainTask = task
            } else {
                task.cancel()
            }
        }
    }

    deinit {
        close()
    }
}
