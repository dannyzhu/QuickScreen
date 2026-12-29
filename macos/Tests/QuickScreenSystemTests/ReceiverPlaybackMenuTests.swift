import AppKit
import AVFoundation
import XCTest
@testable import QuickScreenSystem

@MainActor
final class ReceiverPlaybackMenuTests: XCTestCase {
    func testVideoClickAndSpacePauseWithoutInterferingWithDoubleClick() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let display = ReceiverWindow(present: false)
        defer { display.hide(); player.stop() }
        player.muted = true
        player.play(media.url)
        display.showMedia(player, fullscreen: false)
        let window = try XCTUnwrap(display.window)
        let view = try XCTUnwrap(window.contentView)
        let center = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        func click(_ count: Int) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(center, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: count, pressure: 1))
                if type == .leftMouseDown { view.mouseDown(with: e) } else { view.mouseUp(with: e) }
            }
        }
        func space(repeatKey: Bool = false) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
                charactersIgnoringModifiers: " ", isARepeat: repeatKey, keyCode: 49)))
        }
        let settle = Duration.seconds(NSEvent.doubleClickInterval + 0.10)
        try click(1)
        try await Task.sleep(for: settle)
        XCTAssertFalse(player.isPlaying)
        view.layoutSubtreeIfNeeded()
        let play = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "ResumePlayback" })
        XCTAssertFalse(play.isHidden)
        XCTAssertEqual(play.frame.midX, center.x, accuracy: 1)
        XCTAssertEqual(play.frame.midY, center.y, accuracy: 1)
        try space()
        try space(repeatKey: true)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(play.isHidden)
        try click(1)
        try click(2)
        try await Task.sleep(for: settle)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(display.presentation, .fullscreen)
        player.pause()
        XCTAssertFalse(play.isHidden)
        try click(1)
        try await Task.sleep(for: settle)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(play.isHidden)
        try click(1)
        display.show(player: nil, fullscreen: false)
        try await Task.sleep(for: settle)
        XCTAssertTrue(player.isPlaying)
    }

    private func menu(_ player: ReceiverPlayer) -> NSMenu {
        _ = NSApplication.shared
        let menu = NSMenu()
        ReceiverPlaybackMenu.append(to: menu, player: player)
        menu.update()
        return menu
    }

    private func submenu(_ menu: NSMenu, _ title: String) throws -> NSMenu {
        let result = try XCTUnwrap(menu.item(withTitle: title)?.submenu, title)
        result.update()
        return result
    }

    private func click(_ menu: NSMenu, _ title: String) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title), title)
        XCTAssertTrue(item.isEnabled, title)
        menu.performActionForItem(at: menu.index(of: item))
    }

    func testControlsChangeOnlyCurrentMovieAndKeepPausedWhenChangingSpeed() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: player.player)
        defer { player.stop(); layer.player = nil }
        XCTAssertTrue(menu(player).items.isEmpty)
        player.muted = true
        player.play(media.url)
        for _ in 0..<80 where !player.isReady || player.duration == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let movie = try XCTUnwrap(player.player.currentItem)
        let first = menu(player)
        try click(first, "暂停")
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(first.item(withTitle: "静音")?.state, .on)
        try click(first, "静音")
        XCTAssertFalse(player.muted)
        let volume = try submenu(first, "音量")
        try click(volume, "60%")
        XCTAssertEqual(player.volume, 0.6, accuracy: 0.01)
        let start = player.position
        try click(first, "快进 10 秒")
        for _ in 0..<40 where player.position < start + 9.9 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(player.position, start + 10, accuracy: 0.2)
        try click(first, "快退 10 秒")
        for _ in 0..<40 where player.position > start + 0.1 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(player.position, start, accuracy: 0.2)
        let speeds = try submenu(first, "播放速度")
        XCTAssertEqual(speeds.items.map(\.title), ["1×", "1.25×", "1.5×", "1.75×", "2×"])
        try click(speeds, "1.75×")
        XCTAssertFalse(player.isPlaying)
        let paused = menu(player)
        XCTAssertEqual(try submenu(paused, "播放速度").item(withTitle: "1.75×")?.state, .on)
        try click(paused, "播放")
        XCTAssertEqual(player.player.rate, 1.75)
        XCTAssertTrue(player.player.currentItem === movie)

        player.play(media.url)
        XCTAssertFalse(player.player.currentItem === movie)
        first.performActionForItem(at: first.indexOfItem(withTitle: "静音"))
        XCTAssertFalse(player.muted)
        first.update()
        XCTAssertEqual(first.item(withTitle: "静音")?.isEnabled, false)
    }
}

extension ReceiverPlaybackMenuTests {
    private func playCaptionedMovie(_ media: LocalMedia, on player: ReceiverPlayer) async throws {
        let files = [
            "master.m3u8": """
                #EXTM3U
                #EXT-X-VERSION:4
                #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,URI="sub.m3u8"
                #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,SUBTITLES="subs"
                media.m3u8
                """,
            "sub.m3u8": """
                #EXTM3U
                #EXT-X-TARGETDURATION:12
                #EXTINF:12,
                sample.vtt
                #EXT-X-ENDLIST
                """,
            "sample.vtt": "WEBVTT\n\n00:00:01.000 --> 00:00:11.000\nTest\n"
        ]
        for (name, file) in files {
            try Data((file + "\n").utf8).write(to: media.directory.appendingPathComponent(name))
        }
        player.play(media.url.deletingLastPathComponent().appendingPathComponent("master.m3u8"))
        for _ in 0..<80 where player.heights.isEmpty || player.subtitleNames.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.heights, [180])
        XCTAssertEqual(player.subtitleNames.count, 1)
    }

    func testTracksUseActualChoicesAndReflectAutoManualAndOff() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: player.player)
        defer { player.stop(); layer.player = nil }
        try await playCaptionedMovie(media, on: player)
        let movie = try XCTUnwrap(player.player.currentItem)
        let first = menu(player)
        let quality = try submenu(first, "视频轨道（清晰度上限）")
        XCTAssertEqual(quality.items.map(\.title), ["自动", "最高 180p"])
        XCTAssertEqual(quality.item(withTitle: "自动")?.state, .on)
        try click(quality, "最高 180p")
        XCTAssertEqual(movie.preferredMaximumResolution.height, 180)
        let captions = try submenu(first, "字幕")
        let language = try XCTUnwrap(player.subtitleNames.first)
        XCTAssertEqual(captions.item(withTitle: "关闭")?.state, .on)
        try click(captions, "自动（系统语言）")
        XCTAssertEqual(player.subtitleLanguage, "auto")
        let auto = try submenu(menu(player), "字幕")
        XCTAssertEqual(auto.item(withTitle: "自动（系统语言）")?.state, .on)
        XCTAssertEqual(auto.item(withTitle: language)?.state, .off)
        try click(auto, language)
        XCTAssertEqual(player.selectedSubtitle, 0)
        let manual = menu(player)
        let manualCaptions = try submenu(manual, "字幕")
        XCTAssertEqual(manualCaptions.item(withTitle: language)?.state, .on)
        XCTAssertEqual(manualCaptions.item(withTitle: "自动（系统语言）")?.state, .off)
        try click(manualCaptions, "关闭")
        XCTAssertNil(player.selectedSubtitle)
        let manualQuality = try submenu(manual, "视频轨道（清晰度上限）")
        XCTAssertEqual(manualQuality.item(withTitle: "最高 180p")?.state, .on)
        try click(manualQuality, "自动")
        XCTAssertEqual(movie.preferredMaximumResolution, .zero)
        XCTAssertTrue(player.player.currentItem === movie)
    }

    func testMissingTracksAreDescribedAndMenuDoesNotRetainPlayer() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        weak var owner: ReceiverPlayer?
        let retained: NSMenu
        do {
            let player = ReceiverPlayer(allowLoopback: true)
            owner = player
            player.play(media.url)
            for _ in 0..<80 where !player.isReady { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(player.isReady)
            retained = menu(player)
            let captions = try submenu(retained, "字幕")
            XCTAssertEqual(captions.item(withTitle: "当前片源未提供字幕")?.isEnabled, false)
            XCTAssertNotNil(captions.item(withTitle: "字幕字体")?.submenu)
            XCTAssertEqual(captions.item(withTitle: "关闭")?.isEnabled, false)
            let quality = try submenu(retained, "视频轨道（清晰度上限）")
            XCTAssertEqual(quality.item(withTitle: "当前片源未提供可选档位")?.isEnabled, false)
            player.stop()
        }
        XCTAssertNil(owner)
        retained.update()
        XCTAssertEqual(retained.item(withTitle: "静音")?.isEnabled, false)
    }
}

extension ReceiverPlaybackMenuTests {
    func testSubtitleBottomGap() async throws {
        let suite = "qs-margin-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true, preferences: defaults)
        let display = ReceiverWindow(present: false)
        defer { display.hide(); player.stop() }
        player.muted = true
        try await playCaptionedMovie(media, on: player)
        display.showMedia(player, fullscreen: false)
        player.selectSubtitle(0)
        let view = try XCTUnwrap(display.window?.contentView)
        func gapMenu() throws -> NSMenu {
            try submenu(submenu(menu(player), "字幕"), "底部间距")
        }
        XCTAssertEqual(try gapMenu().items.first?.title, "当前 3 dp")
        func caption() -> CALayer? {
            view.layer?.sublayers?.first { $0.name == "ReceiverCaptions" && !$0.isHidden }
        }
        for _ in 0..<100 where caption() == nil { try await Task.sleep(for: .milliseconds(50)) }
        player.pause()
        let text = try XCTUnwrap(caption())
        XCTAssertEqual(text.frame.minY, 3, accuracy: 0.01)
        try click(gapMenu(), "增加 1 dp")
        XCTAssertEqual(text.frame.minY, 4, accuracy: 0.01)
        view.setFrameSize(NSSize(width: 480, height: 270))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(text.frame.minY, 4, accuracy: 0.01)
        XCTAssertEqual(text.frame.midX, view.bounds.midX, accuracy: 0.01)
        XCTAssertEqual(ReceiverPlayer(allowLoopback: true, preferences: defaults).subtitleBottomDp, 4)
        try click(gapMenu(), "减少 1 dp")
        XCTAssertEqual(text.frame.minY, 3, accuracy: 0.01)
        for _ in 0..<3 { try click(gapMenu(), "减少 1 dp") }
        XCTAssertEqual(text.frame.minY, 0, accuracy: 0.01)
        XCTAssertFalse(try XCTUnwrap(gapMenu().item(withTitle: "减少 1 dp")).isEnabled)
        try click(gapMenu(), "恢复默认（3 dp）")
        XCTAssertEqual(text.frame.minY, 3, accuracy: 0.01)
        XCTAssertEqual(player.selectedSubtitle, 0)
        player.subtitleBottomDp = 100
        XCTAssertFalse(try XCTUnwrap(gapMenu().item(withTitle: "增加 1 dp")).isEnabled)
        player.subtitleBottomDp = 101
        XCTAssertEqual(player.subtitleBottomDp, 100)
        player.selectSubtitle(nil)
        XCTAssertTrue(text.isHidden)
    }

    func testSubtitleStylesTrackLivePlayerAndNeverApplyToReplacement() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: player.player)
        defer { player.stop(); layer.player = nil }
        try await playCaptionedMovie(media, on: player)
        let movie = try XCTUnwrap(player.player.currentItem)
        player.selectSubtitle(0)
        let captions = try submenu(menu(player), "字幕")
        let sizes = try submenu(captions, "字幕字号")
        XCTAssertEqual(sizes.items.map(\.title), ["75%", "100%", "125%", "150%"])
        XCTAssertEqual(sizes.item(withTitle: "100%")?.state, .on)
        try click(sizes, "125%")
        XCTAssertEqual(player.subtitleScale, 1.25)
        XCTAssertEqual(captions.item(withTitle: "字幕背景")?.state, .on)
        try click(captions, "字幕背景")
        XCTAssertFalse(player.subtitleBackground)
        for font in ReceiverPlayer.SubtitleFont.allCases {
            try click(submenu(captions, "字幕字体"), font.rawValue)
            XCTAssertEqual(player.subtitleFont, font)
            let refreshed = try submenu(menu(player), "字幕")
            XCTAssertEqual(try submenu(refreshed, "字幕字体").item(withTitle: font.rawValue)?.state, .on)
        }
        for effect in ReceiverPlayer.SubtitleEffect.allCases {
            try click(submenu(captions, "字幕效果"), effect.rawValue)
            XCTAssertEqual(player.subtitleEffect, effect)
            let refreshed = try submenu(menu(player), "字幕")
            XCTAssertEqual(try submenu(refreshed, "字幕效果").item(withTitle: effect.rawValue)?.state, .on)
        }
        let styled = try submenu(menu(player), "字幕")
        XCTAssertEqual(styled.item(withTitle: "字幕背景")?.state, .off)
        XCTAssertEqual(try submenu(styled, "字幕字号").item(withTitle: "125%")?.state, .on)
        XCTAssertEqual(player.selectedSubtitle, 0)
        XCTAssertTrue(player.player.currentItem === movie)
        player.play(media.url)
        sizes.performActionForItem(at: sizes.indexOfItem(withTitle: "75%"))
        XCTAssertEqual(player.subtitleScale, 1.25)
    }
}

extension ReceiverPlaybackMenuTests {
    func testManualAirPlayMenuDecodes2160AndReturnsToAutomatic() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let ffmpeg = URL(fileURLWithPath: try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile)))
        for (name, size) in [("hd", "1920x1080"), ("uhd", "3840x2160")] {
            let process = Process()
            process.currentDirectoryURL = media.directory
            process.executableURL = ffmpeg
            let codec = name == "hd" ? ["libx264", "-preset", "ultrafast"] :
                ["libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-threads", "6", "-row-mt", "1", "-tile-columns", "2", "-hls_segment_type", "fmp4"]
            process.arguments = ["-v","error","-f","lavfi","-i","color=blue:size=\(size):rate=10:duration=10","-an","-c:v"] +
                codec + ["-g","10","-hls_time","1","-hls_list_size","0",name+".m3u8"]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let header = "#EXTM3U\n#EXT-X-VERSION:7\n"
        let hd = "#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080,CODECS=\"avc1.640028\"\nhd.m3u8\n"
        let uhd = "#EXT-X-STREAM-INF:BANDWIDTH=20000000,RESOLUTION=3840x2160,CODECS=\"vp09.00.51.08\"\nuhd.m3u8\n"
        for (file, body) in [("master", hd+uhd), ("fixed-1080", hd), ("fixed-2160", uhd)] {
            try Data((header + body).utf8).write(to: media.directory.appendingPathComponent(file+".m3u8"))
        }
        let p = ReceiverPlayer(allowLoopback: true)
        let output = ReceiverWindow(present: false)
        defer { p.stop(); output.hide() }
        p.muted = true
        var starts = 0, ends = 0
        p.onStart = { [weak p] in
            starts += 1
            if let p { output.showMedia(p, fullscreen: false) }
        }
        p.onEnd = { ends += 1 }
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string: "http://localhost:\(port)/master.m3u8"))
        XCTAssertTrue(p.playAirPlayPlaylist(url, port: port))
        let view = try XCTUnwrap(output.window?.contentView)
        func waitForFrame(_ height: Int) async throws {
            for _ in 0..<120 where output.pictureSize?.height != CGFloat(height) || p.player.currentItem?.presentationSize.height != CGFloat(height) || p.position < 0.2 {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(output.window?.contentView === view)
            XCTAssertEqual(output.pictureSize, NSSize(width: height * 16 / 9, height: height))
            XCTAssertEqual(p.player.currentItem?.presentationSize.height, CGFloat(height))
            XCTAssertEqual(p.heights, [2160, 1080])
        }
        try await waitForFrame(1080)
        let resume = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "ResumePlayback" })
        XCTAssertTrue(resume.isHidden)
        try click(menu(p), "暂停")
        XCTAssertFalse(resume.isHidden)
        p.rate = 1.5
        p.seek(2)
        for _ in 0..<40 where abs(p.position - 2) > 0.1 { try await Task.sleep(for: .milliseconds(50)) }
        try click(submenu(menu(p), "视频轨道"), "2160p（4K）")
        try await waitForFrame(2160)
        XCTAssertEqual(p.selectedHeight, 2160)
        XCTAssertEqual(p.position, 2, accuracy: 0.3)
        XCTAssertFalse(p.isPlaying)
        XCTAssertFalse(resume.isHidden)
        XCTAssertTrue(p.muted)
        XCTAssertEqual(p.rate, 1.5)
        p.resume()
        XCTAssertTrue(resume.isHidden)
        try click(submenu(menu(p), "视频轨道"), "1080p")
        try await waitForFrame(1080)
        XCTAssertTrue(p.isPlaying)
        try click(submenu(menu(p), "视频轨道"), "自动")
        XCTAssertNil(p.selectedHeight)
        XCTAssertEqual((p.player.currentItem?.asset as? AVURLAsset)?.url, url)
        try await waitForFrame(1080)
        // A failed fixed item must restore the full master, without a stale
        // checkmark that prevents selecting the same quality again.
        p.selectHeight(2160)
        let failed = try XCTUnwrap(p.player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: failed)
        for _ in 0..<80 where p.player.currentItem === failed || !p.isReady {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(p.selectedHeight)
        XCTAssertEqual((p.player.currentItem?.asset as? AVURLAsset)?.url, url)
        p.selectHeight(2160)
        try await waitForFrame(2160)
        XCTAssertEqual(p.selectedHeight, 2160)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(ends, 0)
    }
}
