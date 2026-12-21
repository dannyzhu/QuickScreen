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

/// One bounded FIFO and at most one active drain per stream. Waiting for a
/// video write must never delay the next audio packet.
///
/// Capacities:
/// - Video: max 8 frames (discards broken reference chains on overflow and requests `FORCE_IDR`)
/// - Audio: max 32 packets (drops oldest packet when full)
public final class MediaSendQueue: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public let droppedVideoFrames: Int
        public let droppedAudioPackets: Int
    }

    public let maxVideoFrames: Int
    public let maxAudioPackets: Int

    private let transport: any CastTransporting
    private let activeTokenBox: ActiveCaptureTokenBox?
    private let onVideoFrameDropped: @Sendable () -> Void

    private let lock = NSLock()
    private var videoGeneration: UInt64 = 0
    private var audioGeneration: UInt64 = 0
    private var videoQueue: [(frame: EncodedVideoFrame, token: ActiveCaptureToken?)] = []
    private var audioQueue: [(packet: EncodedAudioPacket, token: ActiveCaptureToken?)] = []
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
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
        var didDrop = false
        lock.withLock {
            guard !isClosed, accepts(token) else { return }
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
            if videoTask == nil {
                let generation = videoGeneration
                videoTask = Task(priority: .userInitiated) { [weak self, transport] in
                    while !Task.isCancelled, let item = self?.nextVideo(generation) {
                        guard self?.accepts(item.token) == true, !Task.isCancelled else { continue }
                        await transport.sendVideoFrame(item.frame)
                    }
                }
            }
        }

        if didDrop && accepts(token) {
            onVideoFrameDropped()
        }
    }

    public func enqueueAudio(_ packet: EncodedAudioPacket, token: ActiveCaptureToken? = nil) {
        lock.withLock {
            guard !isClosed, accepts(token) else { return }
            if audioQueue.count >= maxAudioPackets {
                audioQueue.removeFirst()
                droppedAudioPackets += 1
            }
            audioQueue.append((packet, token))
            if audioTask == nil {
                let generation = audioGeneration
                audioTask = Task(priority: .high) { [weak self, transport] in
                    while !Task.isCancelled, let item = self?.nextAudio(generation) {
                        guard self?.accepts(item.token) == true, !Task.isCancelled else { continue }
                        await transport.sendAudioPacket(item.packet)
                    }
                }
            }
        }
    }

    private func accepts(_ token: ActiveCaptureToken?) -> Bool {
        guard let activeTokenBox else { return true }
        guard let token else { return false }
        return activeTokenBox.matches(token)
    }

    // Installation, dequeue and idle transitions share the enqueue lock. An
    // obsolete worker must not clear its successor's task or consume its data.
    private func nextVideo(_ generation: UInt64) -> (frame: EncodedVideoFrame, token: ActiveCaptureToken?)? {
        lock.withLock {
            guard videoGeneration == generation else { return nil }
            guard !videoQueue.isEmpty else {
                videoTask = nil
                return nil
            }
            return videoQueue.removeFirst()
        }
    }

    private func nextAudio(_ generation: UInt64) -> (packet: EncodedAudioPacket, token: ActiveCaptureToken?)? {
        lock.withLock {
            guard audioGeneration == generation else { return nil }
            guard !audioQueue.isEmpty else {
                audioTask = nil
                return nil
            }
            return audioQueue.removeFirst()
        }
    }

    /// A resize invalidates the video encoder but keeps the audio tap and timeline.
    func clearPendingVideo() {
        let previous = lock.withLock {
            videoGeneration &+= 1
            waitingForKeyframeSince = nil
            videoQueue.removeAll(keepingCapacity: true)
            defer { videoTask = nil }
            return videoTask
        }
        previous?.cancel()
    }

    /// Cancel the old capture's audio work without disturbing video.
    public func clearPendingAudio() {
        let previous = lock.withLock { invalidateAudioLocked(keepCapacity: true) }
        previous?.cancel()
    }

    private func invalidateAudioLocked(keepCapacity: Bool) -> Task<Void, Never>? {
        audioGeneration &+= 1
        audioQueue.removeAll(keepingCapacity: keepCapacity)
        defer { audioTask = nil }
        return audioTask
    }

    /// Discard both streams and start a new generation for the next capture.
    public func reset(resetStats: Bool = false) {
        invalidate(closing: false, resetStats: resetStats)
    }

    /// Reject further input until an explicit reset.
    public func close() {
        invalidate(closing: true, resetStats: false)
    }

    private func invalidate(closing: Bool, resetStats: Bool) {
        let previous = lock.withLock {
            videoGeneration &+= 1
            waitingForKeyframeSince = nil
            videoQueue.removeAll(keepingCapacity: !closing)
            isClosed = closing
            if resetStats {
                droppedVideoFrames = 0
                droppedAudioPackets = 0
            }
            let tasks = (video: videoTask, audio: invalidateAudioLocked(keepCapacity: !closing))
            videoTask = nil
            return tasks
        }
        // Cancellation handlers may call back into the queue.
        previous.audio?.cancel()
        previous.video?.cancel()
    }

    deinit {
        close()
    }
}
