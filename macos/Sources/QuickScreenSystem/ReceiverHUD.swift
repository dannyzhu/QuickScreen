import AppKit

/// A separate layer is necessary here. AppKit can otherwise flatten text
/// behind the AVPlayer and sample-buffer sublayers of the backing view.
@MainActor final class ReceiverHUD: NSTextField {
    static let labels = ["TV分辨", "设备型号", "系统版本", "网络与IP", "CPU信息", "内存信息", "硬件解码",
                         "投屏状态", "传入流", "源→可用", "码率带宽", "质量延迟", "传输统计"]
    private static let audioLabels = ["音频通道", "音频档位", "音频接收", "音频解码", "音频播放", "音频恢复", "声画同步"]

    static func text(_ values: [String], standby: Bool = false, direct: Bool = false, startup: String? = nil) -> String {
        var visibleLabels = labels + audioLabels.prefix(max(0, values.count - labels.count))
        if direct { visibleLabels[9] = "视频链路" }
        var lines = visibleLabels.prefix(standby ? 8 : visibleLabels.count).enumerated().map { i, label in
            label + ": " + (values.indices.contains(i) ? values[i] : "—")
        }
        if let startup, !standby, !direct { lines.append("起播累计: " + startup) }
        return (["QuickScreen 性能与链路调试"] + lines).joined(separator: "\n")
    }

    private var rows: [(NSAttributedString, CGRect)] = []
    private var divider: CGFloat?
    private var badge = NSColor.gray
    private var logicalHeight: CGFloat = 0
    private let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        isHidden = true
        wantsLayer = true
        layer?.zPosition = 10
    }
    required init?(coder: NSCoder) { nil }

    func update(_ text: String) {
        stringValue = text
        rows.removeAll(keepingCapacity: true)
        divider = nil
        isHidden = text.isEmpty
        guard !isHidden else { return }
        let labelColor = NSColor(srgbRed: 0.58, green: 0.64, blue: 0.72, alpha: 1)
        let highlight = NSColor(srgbRed: 0.53, green: 0.94, blue: 0.67, alpha: 1)
        badge = labelColor
        var y: CGFloat = 10
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            let header = i == 0
            if line.hasPrefix("投屏状态:") { divider = y + 2; y += 8 }
            if line.hasPrefix("质量延迟:") {
                if line.contains("优秀") { badge = NSColor(srgbRed: 0.29, green: 0.87, blue: 0.50, alpha: 1) }
                if line.contains("良好") { badge = highlight }
                if line.contains("一般") { badge = NSColor(srgbRed: 0.99, green: 0.83, blue: 0.30, alpha: 1) }
                if line.contains("较差") { badge = NSColor(srgbRed: 0.97, green: 0.44, blue: 0.44, alpha: 1) }
            }
            let value = NSMutableAttributedString(string: line, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: header ? 11.5 : 10.5, weight: header ? .bold : .medium),
                .foregroundColor: line.hasPrefix("投屏状态:") ? highlight : NSColor.white
            ])
            if let end = line.firstIndex(of: ":") {
                let range = NSRange(...end, in: line)
                value.addAttributes([.foregroundColor: labelColor,
                                     .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)], range: range)
                let style = NSMutableParagraphStyle()
                style.headIndent = value.attributedSubstring(from: range).size().width + 6
                value.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: value.length))
            }
            let x: CGFloat = header ? 25 : 12
            let width = 532 - x
            let rect = value.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: options)
            let height = max(14, ceil(rect.height))
            rows.append((value, CGRect(x: x, y: y, width: width, height: height)))
            y += height + 3
        }
        logicalHeight = y + 7
        needsDisplay = true
        superview?.needsLayout = true
    }

    func place(in area: NSRect) {
        guard !isHidden, area.width > 0, area.height > 0 else { return }
        // Scale the fitted panel as a unit so row wrapping stays unchanged.
        let fit = min(max(0.75, min(area.width/960, area.height/540)),
                      area.width/576, area.height/(logicalHeight + 32))
        let scale = fit * 0.70
        let margin = 16 * scale
        frame = CGRect(x: margin, y: area.maxY - margin - logicalHeight*scale,
                       width: 544*scale, height: logicalHeight*scale)
        bounds = CGRect(x: 0, y: 0, width: 544, height: logicalHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let panel = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor.black.withAlphaComponent(0.75).setFill()
        panel.fill()
        NSColor.white.withAlphaComponent(0.2).setStroke()
        panel.stroke()
        if let divider {
            NSColor.white.withAlphaComponent(0.16).setFill()
            NSRect(x: 12, y: divider, width: 520, height: 1).fill()
        }
        badge.setFill()
        NSBezierPath(ovalIn: NSRect(x: 12, y: 14, width: 7, height: 7)).fill()
        for (text, rect) in rows { text.draw(with: rect, options: options) }
    }
}
