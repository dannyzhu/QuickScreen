import AppKit
import AVFoundation

@MainActor
enum ReceiverPlaybackMenu {
    // A menu can stay open while the sender stops or replaces the video.
    // NSMenuItem holds its target weakly. Keep the command alive via
    // representedObject, but never own the player, item or presentation window.
    @MainActor
    private final class Command: NSObject, NSMenuItemValidation {
        weak var player: ReceiverPlayer?
        weak var video: AVPlayerItem?
        let operation: (ReceiverPlayer) -> Void

        init(player: ReceiverPlayer, video: AVPlayerItem, operation: @escaping (ReceiverPlayer) -> Void) {
            self.player = player
            self.video = video
            self.operation = operation
        }

        private var current: ReceiverPlayer? {
            guard let video, let player, player.player.currentItem === video else { return nil }
            return player
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { current != nil }

        @objc func performAction(_ sender: NSMenuItem) {
            if let current { operation(current) }
        }
    }

    static func append(to menu: NSMenu, player: ReceiverPlayer) {
        guard let video = player.player.currentItem else { return }
        func add(_ title: String, to parent: NSMenu, checked: Bool = false, enabled: Bool = true,
                 _ operation: @escaping (ReceiverPlayer) -> Void) {
            let item = parent.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.state = checked ? .on : .off
            guard enabled else { item.isEnabled = false; return }
            let command = Command(player: player, video: video, operation: operation)
            item.representedObject = command
            item.target = command
            item.action = #selector(Command.performAction(_:))
        }

        func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
            let child = NSMenu(title: title)
            parent.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
            return child
        }

        if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
        if player.isPlaying {
            add("暂停", to: menu) { $0.pause() }
        } else {
            add("播放", to: menu) { $0.resume() }
        }
        let seekable = player.isReady && player.duration > 0
        add("快退 10 秒", to: menu, enabled: seekable) { $0.seek(max(0, $0.position - 10)) }
        add("快进 10 秒", to: menu, enabled: seekable) { $0.seek(min($0.duration, $0.position + 10)) }
        add("静音", to: menu, checked: player.muted) { $0.muted.toggle() }

        let volume = submenu("音量", in: menu)
        for level in stride(from: 0, through: 100, by: 10) {
            let gain = Float(level) / 100
            add("\(level)%", to: volume, checked: abs(player.volume - gain) < 0.005) { $0.volume = gain }
        }
        menu.addItem(.separator())
        let speeds = submenu("播放速度", in: menu)
        for speed: Float in [1, 1.25, 1.5, 1.75, 2] {
            add(String(format: "%g×", Double(speed)), to: speeds, checked: player.rate == speed) { $0.rate = speed }
        }

        let quality = submenu(player.isFCUP ? "视频轨道" : "视频轨道（清晰度上限）", in: menu)
        let heights = player.heights
        add("自动", to: quality, checked: player.selectedHeight == nil, enabled: !heights.isEmpty) {
            $0.selectHeight(nil)
        }
        if heights.isEmpty {
            quality.addItem(withTitle: "当前片源未提供可选档位", action: nil, keyEquivalent: "").isEnabled = false
        }
        for height in heights {
            let label = height == 2160 ? "2160p（4K）" : "\(height)p"
            add(player.isFCUP ? label : "最高 \(height)p", to: quality, checked: player.selectedHeight == height) { $0.selectHeight(height) }
        }

        let captions = submenu("字幕", in: menu)
        let languages = player.subtitleNames
        if languages.isEmpty {
            captions.addItem(withTitle: "当前片源未提供字幕", action: nil, keyEquivalent: "").isEnabled = false
        }
        let automatic = player.subtitleLanguage == "auto"
        add("关闭", to: captions, checked: !automatic && player.selectedSubtitle == nil, enabled: !languages.isEmpty) {
            $0.selectSubtitle(nil)
        }
        add("自动（系统语言）", to: captions, checked: automatic, enabled: !languages.isEmpty) { $0.selectAutomaticSubtitle() }
        for (index, name) in languages.enumerated() {
            let label = name.components(separatedBy: .controlCharacters).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = label.isEmpty ? "字幕 \(index + 1)" : String(label.prefix(64))
            add(title, to: captions, checked: !automatic && player.selectedSubtitle == index) {
                $0.selectSubtitle(index)
            }
        }

        captions.addItem(.separator())
        let sizes = submenu("字幕字号", in: captions)
        for scale in ReceiverPlayer.subtitleScales {
            add("\(Int(scale * 100))%", to: sizes, checked: player.subtitleScale == scale) { $0.subtitleScale = scale }
        }
        let gap = submenu("底部间距", in: captions)
        let dp = player.subtitleBottomDp
        gap.addItem(withTitle: "当前 \(dp) dp", action: nil, keyEquivalent: "").isEnabled = false
        add("增加 1 dp", to: gap, enabled: dp < 100) { $0.subtitleBottomDp += 1 }
        add("减少 1 dp", to: gap, enabled: dp > 0) { $0.subtitleBottomDp -= 1 }
        add("恢复默认（3 dp）", to: gap) { $0.subtitleBottomDp = 3 }
        add("字幕背景", to: captions, checked: player.subtitleBackground) { $0.subtitleBackground.toggle() }
        let fonts = submenu("字幕字体", in: captions)
        for font in ReceiverPlayer.SubtitleFont.allCases {
            add(font.rawValue, to: fonts, checked: player.subtitleFont == font) { $0.subtitleFont = font }
        }
        let effects = submenu("字幕效果", in: captions)
        for effect in ReceiverPlayer.SubtitleEffect.allCases {
            add(effect.rawValue, to: effects, checked: player.subtitleEffect == effect) { $0.subtitleEffect = effect }
        }
    }
}
