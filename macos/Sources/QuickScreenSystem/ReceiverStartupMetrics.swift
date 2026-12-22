import AVFoundation
import QuartzCore

/// Elapsed time since opening the local player item. The sender's clock and
/// the time spent preparing that master on the phone are not observable.
@MainActor
final class ReceiverStartupMetrics {
    private let opened = Date()
    private let hostStart = CACurrentMediaTime()
    private var handoffMS: Int?
    private var playlist: TimeInterval?
    private var firstSegment: TimeInterval?
    private var decoded: TimeInterval?
    private var displayed: TimeInterval?

    // Capture only numeric milestones. An event can also carry signed URLs,
    // a session identifier and network details. Never store the event itself.
    @available(macOS 15, *)
    func monitor(_ item: AVPlayerItem, helper: Bool) -> Task<Void, Never>? {
        guard firstSegment == nil || playlist == nil else { return nil }
        let events = item.allMetrics()
        return Task { @MainActor [weak self] in
            do {
                for try await event in events {
                    guard let self, !Task.isCancelled, CACurrentMediaTime() - self.hostStart < 60 else { return }
                    if let manifest = event as? AVMetricHLSPlaylistRequestEvent, self.playlist == nil {
                        self.playlist = self.completed(manifest.mediaResourceRequestEvent)
                        // Only the loopback master can report the separate
                        // phone-to-helper preparation interval.
                        if helper, self.handoffMS == nil, manifest.isMultivariantPlaylist,
                           let metrics = manifest.mediaResourceRequestEvent?.networkTransactionMetrics,
                           let response = metrics.transactionMetrics.last?.response as? HTTPURLResponse,
                           (200...299).contains(response.statusCode),
                           let header = response.value(forHTTPHeaderField: "X-QuickScreen-FCUP-Ms"),
                           let time = Int(header), (0...3_600_000).contains(time) {
                            self.handoffMS = time
                        }
                    } else if let segment = event as? AVMetricHLSMediaSegmentRequestEvent,
                              !segment.isMapSegment, segment.mediaType == .video || segment.mediaType == .muxed,
                              self.firstSegment == nil {
                        self.firstSegment = self.completed(segment.mediaResourceRequestEvent)
                    }
                    if self.firstSegment != nil && self.playlist != nil { return }
                }
            } catch { /* Metrics are optional and must never affect playback. */ }
        }
    }

    @available(macOS 15, *)
    private func completed(_ request: AVMetricMediaResourceRequestEvent?) -> TimeInterval? {
        guard let request, request.errorEvent == nil else { return nil }
        let transaction = request.networkTransactionMetrics?.transactionMetrics.last
        if let response = transaction?.response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) { return nil }
        let elapsed = (transaction?.responseEndDate ?? request.responseEndTime).timeIntervalSince(opened)
        guard elapsed.isFinite, elapsed >= 0, elapsed <= CACurrentMediaTime() - hostStart + 0.1 else { return nil }
        return elapsed
    }

    // AVFoundation does not expose the decoder's completion time or physical
    // scanout. First copied pixel and first display-link target after a
    // successful submission are upper bounds / estimates, not decoder costs.
    func firstPixel() {
        if decoded == nil { decoded = CACurrentMediaTime() - hostStart }
    }

    func firstSubmission(target: CFTimeInterval) {
        if displayed == nil { displayed = max(target, CACurrentMediaTime()) - hostStart }
    }

    func line(recoveries: Int) -> String {
        func ms(_ seconds: TimeInterval?) -> String {
            guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
            return String(format: "%.0f ms", seconds * 1000)
        }
        let handoff = handoffMS.map { "另计 FCUP \($0) ms | " } ?? ""
        return handoff + "清单 \(ms(playlist)) | 首分片 \(ms(firstSegment)) | 解码估算 \(ms(decoded)) | 显示估算 \(ms(displayed)) | 回退 \(recoveries)"
    }
}
