import AppKit
import AVFoundation
import XCTest
@testable import QuickScreenSystem

@MainActor
final class ReceiverPlaybackMenuTests: XCTestCase {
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
