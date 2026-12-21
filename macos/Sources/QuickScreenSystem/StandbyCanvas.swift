import AppKit

private extension NSColor {
    convenience init(rgb: Int, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
}

/// Mirrors StandbyScreen.kt's 960 × 540 dp design. Use a single scale for fonts,
/// radii and margins. The two columns divide the available width, even on ultrawide screens.
@MainActor
final class StandbyCanvas {
    unowned let view: NSView
    private let background = CAGradientLayer()
    let poster = CALayer()
    private let shadow = CAGradientLayer()
    private let panel = CALayer()
    private let guide = CAGradientLayer()
    private let badges = (0..<3).map { _ in CALayer() }
    private let tv = CALayer()
    private let pinBadge = CALayer()
    private let qrFrame = CALayer()
    private let qrImage = CALayer()
    private var cachedGuide: URL?
    let logo = NSImageView()
    private var fields: [String: NSTextField] = [:]
    private var used = Set<String>()
    private var scale: CGFloat = 1
    private var width: CGFloat = 960
    private var height: CGFloat = 540
    private var shift = CGPoint.zero
    var style = MacReceiver.Settings()
    var name = "", code = "", host = "", pin = ""
    var networkLink: ReceiverLink = .lan
    var airPlay = false, hasPoster = false, lightPoster = false
    var management: URL?
    private var address: String { style.showQuickCode ? host : "" }
    private var quick: String { style.showQuickCode ? code : "" }
    private var direct: Bool { !host.isEmpty || !code.isEmpty }
    private var centered: Bool { style.infoAlign == "center" }
    private var immersive: Bool { ["minimal", "immersive"].contains(style.template) }
    private var meeting: Bool { ["meeting", "guide"].contains(style.template) }
    private var light: Bool { style.cardTheme == "light" || (style.cardTheme == "auto" && lightPoster && hasPoster) }
    private let time = DateFormatter()
    private let date = DateFormatter()

    init(_ view: NSView) {
        self.view = view
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        background.colors = [0x090E1A, 0x121C33, 0x0B1324].map { NSColor(rgb: $0).cgColor }
        for layer in [background, guide] {
            layer.startPoint = CGPoint(x: 0, y: 1)
            layer.endPoint = CGPoint(x: 1, y: 0)
        }
        poster.name = "WallpaperSurface"
        poster.masksToBounds = true
        poster.backgroundColor = NSColor(rgb: 0x090E1A).cgColor
        shadow.startPoint = CGPoint(x: 0, y: 0.5)
        shadow.endPoint = CGPoint(x: 1, y: 0.5)
        panel.name = "BrandInfoPanel"
        guide.name = "CastGuideCard"
        let layers: [CALayer] = [background, poster, shadow, guide, panel, tv, pinBadge] + badges
        qrImage.name = "GuideQR"
        qrImage.minificationFilter = .nearest
        qrImage.magnificationFilter = .nearest
        for item in layers + [qrFrame, qrImage] { view.layer?.addSublayer(item) }
        logo.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(logo)
        date.locale = Locale(identifier: "zh_CN")
        date.dateFormat = "yyyy年MM月dd日 · EEEE"
    }

    private func frame(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat, fixed: Bool = false) -> NSRect {
        NSRect(x: (x + (fixed ? 0 : shift.x)) * scale,
               y: (height - top - max(0, h) - (fixed ? 0 : shift.y)) * scale,
               width: max(0, w * scale), height: max(0, h * scale))
    }

    private func box(_ layer: CALayer, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat,
                     _ h: CGFloat, _ radius: CGFloat, _ color: NSColor) {
        layer.isHidden = false
        layer.frame = frame(x, y, w, h)
        layer.cornerRadius = radius * scale
        layer.backgroundColor = color.cgColor
    }

    @discardableResult private func label(_ key: String, _ title: String, _ x: CGFloat, _ y: CGFloat,
        _ w: CGFloat, _ size: CGFloat, _ color: NSColor, _ weight: NSFont.Weight = .regular,
        lines: Int = 1, center: Bool = false, fit: Bool = false) -> CGFloat {
        guard !title.isEmpty, w > 1 else { return 0 }
        let field: NSTextField
        if let previous = fields[key] { field = previous }
        else {
            field = NSTextField(labelWithString: "")
            field.identifier = NSUserInterfaceItemIdentifier(key)
            field.isSelectable = false
            fields[key] = field
            view.addSubview(field)
        }
        used.insert(key)
        field.isHidden = false
        field.stringValue = title
        field.textColor = color
        field.alignment = center ? .center : .left
        field.maximumNumberOfLines = lines
        field.cell?.wraps = lines > 1
        field.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        var font = key == "clock" ? NSFont.monospacedDigitSystemFont(ofSize: size * scale, weight: weight)
                                 : NSFont.systemFont(ofSize: size * scale, weight: weight)
        let natural = (title as NSString).size(withAttributes: [.font: font]).width + 4
        if fit && natural > w * scale {
            font = NSFont.systemFont(ofSize: size * scale * max(0.58, (w * scale - 4) / natural), weight: weight)
        }
        field.font = font
        let count: CGFloat = lines > 1 && natural > w * scale ? 2 : 1
        let h = ceil(size * 1.26 * count)
        field.frame = frame(x - 1, y, w + 2, h + 2)
        return h
    }

    func redraw() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        used.removeAll(keepingCapacity: true)
        scale = min(bounds.width / 960, bounds.height / 540)
        width = bounds.width / scale
        height = bounds.height / scale
        let phase = CGFloat(Int(Date().timeIntervalSince1970 / 60) % 360) * .pi / 180
        shift = style.oledPixelShift ? CGPoint(x: 3 * cos(3 * phase), y: 3 * sin(2 * phase)) : .zero
        let left = width * (1 - min(0.58, max(0.24, CGFloat(style.panelWidthPct) / 100)))
        let opacity = min(1, max(0, CGFloat(style.panelBgOpacityPct) / 100))
        background.frame = bounds
        poster.isHidden = !hasPoster || meeting
        poster.frame = immersive ? bounds : frame(36, 36, left - 36, height - 72, fixed: true)
        poster.cornerRadius = immersive ? 0 : 24 * scale
        shadow.isHidden = !immersive
        shadow.frame = bounds
        shadow.colors = [0, 0.25, 0.45].map { NSColor(rgb: 0x090E1A, alpha: opacity * $0).cgColor }
        for layer in [guide, tv, pinBadge] + badges { layer.isHidden = true }
        let clearance = drawQR(width: left)
        if style.standbyGuide && (meeting || !hasPoster) {
            drawGuide(width: left - 36 - (immersive ? 16 : 0), clearance: clearance)
        }
        let x = left + CGFloat(style.panelMarginLeftDp), y = CGFloat(style.panelMarginTopDp)
        let w = max(110, width - x - CGFloat(style.panelMarginRightDp))
        let h = max(120, height - y - CGFloat(style.panelMarginBottomDp))
        box(panel, x, y, w, h, 24, NSColor(rgb: light ? 0xF8FAFC : 0x0F172A, alpha: opacity))
        drawBrand(x: x, y: y, width: w, height: h)
        for (key, field) in fields where !used.contains(key) {
            field.stringValue = ""
            field.isHidden = true
        }
    }

    private func drawBrand(x: CGFloat, y: CGFloat, width w: CGFloat, height h: CGFloat) {
        let primary = NSColor(rgb: light ? 0x0F172A : 0xF8FAFC)
        let secondary = NSColor(rgb: light ? 0x334155 : 0xCBD5E1)
        let accent = NSColor(rgb: light ? 0x1D4ED8 : 0x93C5FD)
        let narrow = w < 240, hasLogo = style.logoVisible && logo.image != nil
        let title = style.companyName.trimmingCharacters(in: .whitespacesAndNewlines)
        let logoSize = CGFloat(style.logoHeightDp), titleSize = CGFloat(style.titleFontSizeSp)
        let roomSize = CGFloat(style.roomFontSizeSp), clockSize = CGFloat(style.timeFontSizeSp)
        let dateSize = CGFloat(style.dateFontSizeSp)
        var estimate: CGFloat = (hasLogo ? logoSize : 0) + (title.isEmpty ? 0 : titleSize * 1.45)
        estimate += (style.standbyClock ? clockSize * 1.25 : 0) + (style.standbyDate ? dateSize * 1.5 : 0)
        estimate += roomSize * (narrow ? 2.5 : 1.45) + (style.welcomeNotice.isEmpty ? 0 : 44)
        // Keep Android's typography at regular dimensions, but reserve the
        // connection details and footer even at the maximum 96dp margins.
        let factor = min(1, max(0.48, max(160, h - 194) / max(1, estimate)),
                         max(0.28, (h - 154) / max(1, estimate)))
        let tight = factor < 0.85
        let pad: CGFloat = narrow ? 16 : 24
        let vPad: CGFloat = tight ? 14 : 22
        let gap: CGFloat = tight ? 6 : 14
        let start = x + pad, line = w - 2 * pad
        var top = y + vPad
        let now = Date()
        time.dateFormat = style.clock24h ? "HH:mm" : "hh:mm a"
        let room = max(16, floor(roomSize * (0.5 + 0.5 * factor)))
        let badge = min(40, room)
        logo.isHidden = !hasLogo
        if hasLogo {
            let size = max(24, floor(logoSize * factor))
            logo.frame = frame(start, top, line, size)
            logo.imageAlignment = centered ? .alignCenter : .alignLeft
            top += size + gap
        }
        if !title.isEmpty {
            top += label("company", title, start, top, line, max(18, floor(titleSize * factor)),
                         primary, .bold, lines: tight ? 1 : 2, center: centered) + gap
        }
        if style.standbyClock {
            top += label("clock", time.string(from: now), start, top, line, max(28, floor(clockSize * factor)),
                         primary, .semibold, center: centered, fit: true)
        }
        if style.standbyDate {
            top += label("date", date.string(from: now), start, top + 2, line, max(12, floor(dateSize * factor)),
                         secondary, center: centered, fit: true) + 2
        }
        if style.standbyClock || style.standbyDate { top += gap }
        let nameWidth = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: room * scale, weight: .semibold)]).width / scale + 4
        let offset = centered ? max(0, (line - nameWidth - 10 - badge) / 2) : 0
        let nameH = label("discoveryName", name, start + offset + badge + 10, top, line - offset - badge - 10,
                          room, primary, .semibold, lines: tight ? 1 : 2)
        let badgeY = top + max(0, nameH - badge) / 2
        box(tv, start + offset, badgeY, badge, badge, 6, accent.withAlphaComponent(0.2))
        label("tv", "TV", start + offset, badgeY + badge * 0.24, badge, min(room * 0.42, 18), accent, .bold, center: true)
        top += nameH + (tight ? 4 : 8)
        if !tight && style.showWifiHint && !style.wifiSsid.isEmpty {
            var text = "Wi-Fi: " + style.wifiSsid
            if !style.wifiPassword.isEmpty { text += "  ·  密码: " + style.wifiPassword }
            top += label("wifi", text, start, top, line, 13, secondary, center: centered)
        }
        if style.showQuickCode {
            let first = !direct ? "未连接局域网 · 请检查网络" : quick.isEmpty ? "电脑直连地址" : "电脑快连码  " + quick
            let second = quick.isEmpty || address.isEmpty ? address : "IP 地址  " + address
            top += label("quick", first, start, top + 4, line, 15, accent, .bold, center: centered, fit: true) + 4
            top += label("address", second, start, top + 2, line, 13, secondary, .medium, center: centered, fit: true) + 2
        }
        if !pin.isEmpty {
            let size = min(line, 180), px = start + (centered ? (line - size) / 2 : 0)
            box(pinBadge, px, top + 4, size, 26, 8, NSColor(rgb: light ? 0xFEF3C7 : 0xFCD34D, alpha: light ? 1 : 0.2))
            label("pin", "防误投 4 位 PIN: " + pin, px + 4, top + 7, size - 8, 15,
                  NSColor(rgb: light ? 0xB45309 : 0xFCD34D), .bold, center: true, fit: true)
            top += 30
        }
        let mode = ReceiverSystemMetrics.displayMode(view.window?.screen ?? NSScreen.main)
        let network = direct ? networkLink.standby(publicSSID: style.showWifiHint ? style.wifiSsid : nil) : "网络未连接"
        let summary = mode + " · " + network
        var engine = "QuickScreen"
        if Bundle.main.bundleURL.pathExtension == "app", let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            engine += " v" + version
        }
        if airPlay { engine += " · AirPlay" }
        if let port = host.split(separator: ":").last, host.contains(":"), UInt16(port) != nil {
            engine += " · Direct:" + port
        }

        // Like the TV, let each footer entry wrap once if space permits.
        let bottom = y + h - vPad
        var spare = max(0, bottom - top - 35)
        func rows(_ text: String, _ weight: NSFont.Weight) -> Int {
            let font = NSFont.systemFont(ofSize: 12 * scale, weight: weight)
            guard spare >= 15, (text as NSString).size(withAttributes: [.font: font]).width + 4 > line * scale else { return 1 }
            spare -= 15
            return 2
        }
        let displayRows = rows(summary, .medium), engineRows = rows(engine, .regular)
        let engineY = bottom - (engineRows == 1 ? 16 : 31)
        let footer = engineY - 3 - (displayRows == 1 ? 16 : 31)
        if !tight && footer - top >= 23 {
            label("notice", style.welcomeNotice, start, top + 6, line, 13, secondary, lines: footer - top >= 42 ? 2 : 1, center: centered)
        }
        if footer >= top {
            label("display", summary, start, footer, line, 12, secondary.withAlphaComponent(0.86), .medium,
                  lines: displayRows, center: centered, fit: displayRows == 1)
            label("engine", engine, start, engineY, line, 12, secondary.withAlphaComponent(0.72),
                  lines: engineRows, center: centered, fit: engineRows == 1)
        }
    }

    /// The desktop admin is loopback-only. Only advertise this receiver's
    /// public, credential-free onboarding page; never a settings URL.
    private func drawQR(width available: CGFloat) -> CGFloat {
        guard !style.hideStandbyQr, let url = management,
              url.scheme == "http", let hostname = url.host, let port = url.port, port > 0,
              hostname == host.split(separator: ":").first.map(String.init),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.absoluteString == "http://\(hostname):\(port)/guide" else {
            qrFrame.isHidden = true
            qrImage.isHidden = true
            qrImage.contents = nil
            cachedGuide = nil
            return 0
        }
        if cachedGuide != url {
            qrImage.contents = ReceiverGuide.qr(url)
            cachedGuide = url
        }
        guard qrImage.contents != nil else { return 0 }
        let size = min(180, max(24, CGFloat(style.qrSizeDp)))
        let pad = min(14, max(3, size * 0.11))
        let gap = min(12, max(6, size * 0.14))
        let radius = min(18, max(5, size * 0.16))
        let titleSize = min(20, max(10, size * 0.165))
        let addressSize = min(15, max(9, size * 0.13))
        let line = min(available - 36 - 2 * pad - size - gap, max(10 * titleSize, addressSize * 16))
        let showText = style.qrShowText && line >= 90
        let x: CGFloat = 36
        let cardHeight = max(size, showText ? (titleSize + addressSize) * 1.3 : 0)
        let top = height - 32 - cardHeight - 2 * pad
        box(qrFrame, x, top, 2 * pad + size + (showText ? gap + line : 0), cardHeight + 2 * pad, radius, .white)
        qrImage.isHidden = false
        qrImage.frame = frame(x + pad, top + pad + (cardHeight - size) / 2, size, size)
        if showText {
            let start = x + pad + size + gap
            let textTop = top + pad + (cardHeight - (titleSize + addressSize) * 1.3) / 2
            label("qrTitle", "手机扫码查看投屏指引", start, textTop, line, titleSize, NSColor(rgb: 0x0F172A), .bold, fit: true)
            label("qrURL", url.absoluteString, start, textTop + titleSize * 1.3, line, addressSize, NSColor(rgb: 0x475569), fit: true)
        }
        return size + 36
    }

    private func drawGuide(width w: CGFloat, clearance: CGFloat) {
        let h = height - 72 - clearance
        box(guide, 36, 36, w, h, 24, NSColor(rgb: 0x111A2E, alpha: 0.8))
        guide.colors = meeting ? nil : [0x132247, 0x0F172A, 0x1E1B4B].map { NSColor(rgb: $0).cgColor }
        let content = w - 56
        let blue = NSColor(rgb: 0x93C5FD), green = NSColor(rgb: 0x86EFAC), violet = NSColor(rgb: 0xA5B4FC)
        let warning = NSColor(rgb: 0xFCD34D)
        let target = quick.isEmpty ? address : quick
        let manual = !target.isEmpty
        let qr = clearance > 0
        let compressed = h < 390
        let stepHeight: CGFloat = meeting ? min(98, (h - 105) / 3 - 9) : min(98, (h - 165) / 2)
        func step(_ i: Int, _ y: CGFloat, _ badge: String, _ title: String, _ detail: String, _ tint: NSColor) {
            let pad = min(12, max(4, (stepHeight - 72) / 2))
            box(badges[i], 64, y, content, stepHeight, 16, NSColor.white.withAlphaComponent(0.157))
            let size: CGFloat = compressed ? 15 : 18
            let line = content - 32
            let titleY = y + pad + (compressed ? 14 : 16)
            label("badge\(i)", badge, 80, y + pad, line, compressed ? 11 : 12, tint, .bold)
            label("title\(i)", title, 80, titleY, line, size, .white, .semibold, fit: true)
            if stepHeight >= 64 {
                label("detail\(i)", detail, 80, titleY + size * 1.3, line, compressed ? 12 : 13,
                      NSColor(rgb: 0xCBD5E1), lines: stepHeight >= 70 ? 2 : 1)
            }
        }
        if meeting {
            label("heading", "投屏到「\(name)」", 64, 64, content, 30, .white, .bold, fit: true)
            guard direct else {
                step(0, 116, "网络离线", "请先检查 Mac 网络连接", "连接同一局域网后再选择接收设备。", NSColor(rgb: 0xFCA5A5))
                return
            }
            let gap: CGFloat = compressed ? 8 : 14
            step(0, 116, airPlay ? "iPhone / iPad · AirPlay 就绪" : "iPhone / iPad · AirPlay 未就绪",
                 airPlay ? "屏幕镜像中选择「\(name)」" : "AirPlay 暂不可用",
                 airPlay ? "控制中心 → 屏幕镜像中选择「\(name)」即可镜像或视频直投。" : "请检查接收服务中的 AirPlay 开关和投屏 PIN 设置。",
                 airPlay ? blue : warning)
            step(1, 116 + stepHeight + gap, "macOS · QuickScreen Direct 就绪", "一键镜像 / 扩展副屏 / 单窗口共享",
                 "打开 QuickScreen 桌面客户端，选择「\(name)」即可镜像、无线扩展副屏或单窗口共享。", green)
            if manual {
                var detail = quick.isEmpty ? "直连地址：\(address)（手动输入地址连接）" : "电脑快连码：\(quick)   ·   直连地址：\(address)"
                if qr { detail += " · 扫左下角二维码查看投屏指引。" }
                step(2, 116 + 2 * (stepHeight + gap), "手动定位连接（无需组播发现）",
                     quick.isEmpty ? "直连地址 \(address)" : "电脑快连码 \(quick)", detail, violet)
            }
        } else {
            label("eyebrow", "快速投屏指引", 64, 64, content, 15, blue, .bold)
            label("heading", "连接到「\(name)」", 64, 89, content, 30, .white, .bold, fit: true)
            var info = manual ? "当前\(quick.isEmpty ? "直连地址" : "快连码")：\(target)" : "请连接同一局域网"
            if airPlay { info += " · iPhone / iPad 也可在控制中心「屏幕镜像」直接选择「\(name)」。" }
            let start = 36 + (h - 2 * stepHeight - 16 + 46) / 2
            let action = manual ? (quick.isEmpty ? "输入右侧直连地址" : "输入右侧快连码") : "选择接收设备"
            step(0, start, "STEP 1 · 电脑 / 手机投屏（非扫码入口）",
                 "① 电脑投屏：打开 QuickScreen \(action)", info, green)
            step(1, start + stepHeight + 16, "STEP 2 · 大屏海报与运维管理", "② 管理员配置：打开本机接收设置",
                 "在 Mac 版 QuickScreen 的接收设置中上传企业海报、修改房间名或管理投屏策略。", violet)
            label("tip", "按 ⌘K 或右键选择「播放控制」可随时打开控制面板", 64, 36 + h - 45,
                  content, 13, NSColor(rgb: 0x94A3B8), fit: true)
        }
    }
}
