import AppKit
import AVFoundation

/// AVFoundation still selects and times the cues. Position the whole text block
/// in view points, independent of the video resolution and Retina backing scale.
@MainActor
final class ReceiverCaptions: NSObject, @preconcurrency AVPlayerItemLegibleOutputPushDelegate {
    let text = CATextLayer()
    private weak var player: ReceiverPlayer?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemLegibleOutput?
    private var bounds = CGRect.zero
    private var cue = ""

    init(player: ReceiverPlayer) {
        self.player = player
        super.init()
        text.name = "ReceiverCaptions"
        text.alignmentMode = .center
        text.isWrapped = true
        text.isHidden = true
        text.zPosition = 0.5
    }

    func attach(_ next: AVPlayerItem?) {
        if let output {
            output.setDelegate(nil, queue: nil)
            item?.remove(output)
        }
        output = nil
        item = next
        clear()
        guard let next else { return }
        let sink = AVPlayerItemLegibleOutput()
        sink.suppressesPlayerRendering = true
        sink.setDelegate(self, queue: .main)
        next.add(sink)
        output = sink
    }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        guard output === self.output, player?.selectedSubtitle != nil else { return }
        cue = strings.map(\.string).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        redraw()
    }

    func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        if output === self.output { clear() }
    }

    func clear() {
        cue = ""
        redraw()
    }

    func resize(bounds: CGRect, scale: CGFloat) {
        guard bounds != self.bounds || scale != text.contentsScale else { return }
        self.bounds = bounds
        text.contentsScale = scale
        redraw()
    }

    func redraw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let player, !cue.isEmpty, !bounds.isEmpty else {
            text.isHidden = true
            text.string = nil
            return
        }
        let size = max(10, min(bounds.height, bounds.width * 9 / 16) * 0.053 * player.subtitleScale)
        let font: NSFont
        switch player.subtitleFont {
        case .automatic, .sansSerif: font = .systemFont(ofSize: size, weight: .medium)
        case .serif: font = NSFont(name: "Times New Roman", size: size) ?? .systemFont(ofSize: size)
        case .monospace: font = .monospacedSystemFont(ofSize: size, weight: .medium)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        var style: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white,
                                                    .paragraphStyle: paragraph]
        if player.subtitleEffect == .outline {
            style[.strokeColor] = NSColor.black
            style[.strokeWidth] = -4
        }
        let effect = player.subtitleEffect
        text.shadowOpacity = [.shadow, .raised, .depressed].contains(effect) ? 1 : 0
        text.shadowOffset = CGSize(width: 0, height: effect == .depressed ? 1 : -1)
        text.shadowRadius = effect == .shadow ? 2 : 0
        text.backgroundColor = NSColor.black.withAlphaComponent(player.subtitleBackground ? 0.68 : 0).cgColor
        let content = NSAttributedString(string: cue, attributes: style)
        let limit = bounds.width * 0.94
        let rect = content.boundingRect(with: CGSize(width: limit, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        let w = min(bounds.width, ceil(rect.width) + 8)
        let h = min(bounds.height, ceil(rect.height) + 2)
        let y = min(CGFloat(player.subtitleBottomDp), bounds.height - h)
        text.frame = CGRect(x: bounds.midX - w / 2, y: bounds.minY + y, width: w, height: h)
        text.string = content
        text.isHidden = false
    }
}
