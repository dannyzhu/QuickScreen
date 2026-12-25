import AVFoundation
import VideoToolbox
import CoreImage
import XCTest
import Foundation
import QuickScreenSystem

final class ReceiverPlayerTests: XCTestCase {
    @MainActor
    func testRejectUnsafeURLWithoutTakingOver() async throws {
        let player = ReceiverPlayer()
        var starts = 0
        player.onStart = { starts += 1 }
        for unsafe in ["file:///etc/hosts", "http://user:pass@example.invalid", "data:text/html,hello",
                       "http://169.254.169.254/test", "https://0.0.0.0/test", "http://127.0.0.1/test", "http://2130706433/test", "http://localhost/test", "http://[::ffff:7f00:1]/v", "http://127.1/secret", "http://[fe80::29]/x"] {
            player.play(try XCTUnwrap(URL(string: unsafe)))
            XCTAssertFalse(player.isActive)
            XCTAssertNil(player.player.currentItem)
        }
        XCTAssertEqual(starts, 0)
    }
}

/// Only synthetic, silent H.264 media. Accept requests only from the same machine, default to loopback.
@MainActor
final class LocalMedia {
    let url: URL
    let process = Process()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init(host: String = "127.0.0.1", color: String = "black") throws {
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg","/usr/local/bin/ffmpeg"].first(where: FileManager.default.isExecutableFile)
            else { throw XCTSkip("Install ffmpeg to run synthetic HLS playback") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = Process()
        encoder.currentDirectoryURL = directory
        encoder.executableURL = URL(fileURLWithPath: ffmpeg)
        encoder.arguments = ["-v","error","-f","lavfi","-i","color=\(color):size=320x180:rate=15:duration=12","-an",
            "-c:v","libx264","-preset","ultrafast","-g","15","-hls_time","1","-hls_list_size","0","media.m3u8"]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus, 0)
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u","-c","""
            from http.server import ThreadingHTTPServer,SimpleHTTPRequestHandler
            class LocalHandler(SimpleHTTPRequestHandler):
                def do_NOTIFY(self):
                    with open("lastchange", "wb") as output:
                        output.write(self.rfile.read(int(self.headers["Content-Length"])))
                    self.send_response(200)
                    self.end_headers()
                def end_headers(self):
                    if self.path == "/master.m3u8":
                        self.send_header("X-QuickScreen-FCUP-Ms", "137")
                    return super().end_headers()
                def send_head(self):
                    if self.path.startswith("/master.m3u8?height=") and self.path.split("=")[1].isdigit():
                        self.path = "/fixed-" + self.path.split("=")[1] + ".m3u8"
                    if self.path == "/pending.m3u8":
                        from pathlib import Path
                        Path("pending-seen").touch()
                        self.send_response(503)
                        self.send_header("Cache-Control", "no-store")
                        self.send_header("Retry-After", "1")
                        self.end_headers()
                        return
                    if self.path == "/redirect.mp4":
                        self.send_response(302)
                        self.send_header("Location", "file:///denied")
                        self.end_headers()
                        return
                    return super().send_head()
            import sys
            class LocalServer(ThreadingHTTPServer):
                def verify_request(self, request, address):
                    return address[0] == sys.argv[1]
            server = LocalServer((sys.argv[1],0), LocalHandler)
            print(server.server_port)
            server.serve_forever()
            """, host]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        url = try XCTUnwrap(URL(string: "http://\(host):\(port)/media.m3u8"))
    }

    func finish() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: directory)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testSilentStreamSeekRateVolumeAndEnd() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { layer.player = nil }
        var events = [String]()
        p.onStart = { events.append("start") }
        p.onEnd = { events.append("end") }
        p.muted = true
        p.volume = 0.25
        p.play(media.url)
        for _ in 0..<80 where p.position < 0.2 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThan(p.position, 0.1, "state \(p.player.status.rawValue) · \(String(describing: p.player.reasonForWaitingToPlay)) · rate \(p.player.rate) · \(String(describing: p.player.currentItem?.error))")
        XCTAssertEqual(p.duration, 12, accuracy: 0.15)
        p.pause()
        XCTAssertFalse(p.isPlaying)
        p.seek(5)
        for _ in 0..<20 where p.position < 4.8 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(p.position, 5, accuracy: 0.2)
        p.rate = 1.75
        XCTAssertFalse(p.isPlaying)
        p.resume()
        XCTAssertTrue(p.isPlaying)
        XCTAssertEqual(p.player.rate, 1.75)
        XCTAssertTrue(p.player.isMuted)
        XCTAssertEqual(p.player.volume, 0.25)
        p.stop()
        p.stop()
        XCTAssertEqual(events, ["start","end"])
        XCTAssertNil(p.player.currentItem)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testNaturalEndClearsOnlyCurrentItem() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { layer.player = nil }
        var ends = 0
        p.onEnd = { ends += 1 }
        p.play(media.url)
        let first = try XCTUnwrap(p.player.currentItem)
        p.play(media.url)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
        for _ in 0..<50 where p.duration == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(p.isPlaying)
        p.seek(11.8)
        for _ in 0..<30 where p.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(p.isActive)
        XCTAssertEqual(ends, 2)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testSelectVideoLimitAndCaptionsInPlace() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let base = media.url.deletingLastPathComponent()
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
        for (name, file) in files { try Data((file + "\n").utf8).write(to: media.directory.appendingPathComponent(name)) }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        p.play(base.appendingPathComponent("master.m3u8"))
        let item = try XCTUnwrap(p.player.currentItem)
        for _ in 0..<50 where p.heights.isEmpty || p.subtitleNames.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(p.heights, [180])
        XCTAssertEqual(p.subtitleNames.count, 1)
        p.selectHeight(180)
        XCTAssertEqual(item.preferredMaximumResolution.height, 180)
        p.selectSubtitle(0)
        XCTAssertEqual(p.selectedSubtitle, 0)
        p.subtitleFont = .monospace
        p.subtitleEffect = .outline
        XCTAssertEqual(p.selectedSubtitle, 0)
        XCTAssertEqual(p.selectedHeight, 180)
        let attributes = try XCTUnwrap(item.textStyleRules?.first?.textMarkupAttributes)
        XCTAssertEqual(attributes[kCMTextMarkupAttribute_GenericFontFamilyName as String] as? String,
                       kCMTextMarkupGenericFontName_Monospace as String)
        XCTAssertEqual(attributes[kCMTextMarkupAttribute_CharacterEdgeStyle as String] as? String,
                       kCMTextMarkupCharacterEdgeStyle_Uniform as String)
        p.selectSubtitle(nil)
        XCTAssertNil(p.selectedSubtitle)
        p.selectHeight(nil)
        XCTAssertNil(p.selectedHeight)
        XCTAssertEqual(item.preferredMaximumResolution, .zero)
        XCTAssertTrue(item === p.player.currentItem)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testAirPlayPlaylistUsesOnlyThisHelpersExactEndpoint() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        try FileManager.default.copyItem(at: media.directory.appendingPathComponent("media.m3u8"),
                                         to: media.directory.appendingPathComponent("master.m3u8"))
        let p = ReceiverPlayer()
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        let port = UInt16(try XCTUnwrap(media.url.port))
        let valid = "http://localhost:\(port)/master.m3u8"
        for wrong in [valid + "?x=1", valid + "#1", valid + "/..", valid.replacingOccurrences(of: "localhost", with: "127.0.0.1"),
                      valid.replacingOccurrences(of: "localhost", with: "localhost@other.invalid")] {
            XCTAssertFalse(p.playAirPlayPlaylist(try XCTUnwrap(URL(string: wrong)), port: port))
        }
        let url = try XCTUnwrap(URL(string: valid))
        XCTAssertFalse(p.playAirPlayPlaylist(url, port: 0))
        XCTAssertFalse(p.playAirPlayPlaylist(url, port: port &- 1))
        XCTAssertTrue(p.playAirPlayPlaylist(url, port: port))
        for _ in 0..<50 where p.position == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(p.position, 0)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testEarlySeekResolvesWhenReadyAndCannotEscapeIntoNextStream() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        p.play(media.url)
        p.seek(3)
        p.seek(7)
        for _ in 0..<30 where p.position < 6.9 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThanOrEqual(p.position, 6.9)
        p.play(media.url)
        p.seek(10)
        p.stop()
        p.play(media.url)
        for _ in 0..<40 where p.position == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(p.position, 0)
        XCTAssertLessThan(p.position, 2)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testSubtitleLanguageSurvivesReorderingAndPreservesChineseScript() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let suite = "qs-tests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        func manifest(_ name: String, language: [String]) throws -> URL {
            let tracks = language.enumerated().map { i, tag in
                """
                #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="PrivateLabel-\(tag)",LANGUAGE="\(tag)",DEFAULT=\(i == 0 ? "YES" : "NO"),AUTOSELECT=YES,URI="sub.m3u8?\(tag)"
                """
            }
            let body = """
                #EXTM3U
                #EXT-X-VERSION:4
                \(tracks.joined(separator:"\n"))
                #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,SUBTITLES="subs"
                media.m3u8

                """
            try Data(body.utf8).write(to: media.directory.appendingPathComponent(name))
            return media.url.deletingLastPathComponent().appendingPathComponent(name)
        }
        try Data("#EXTM3U\n#EXT-X-TARGETDURATION:12\n#EXTINF:12,\nsub.vtt\n#EXT-X-ENDLIST\n".utf8)
            .write(to: media.directory.appendingPathComponent("sub.m3u8"))
        try Data("WEBVTT\n\n00:00:01.000 --> 00:00:11.000\nTest\n".utf8)
            .write(to: media.directory.appendingPathComponent("sub.vtt"))
        let first = try manifest("first.m3u8",language:["en","zh-CN"])
        let next = try manifest("next.m3u8",language:["zh-Hans","zh-TW","en"])
        let other = try manifest("other.m3u8",language:["zh-HK","en"])
        let p = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        func load(_ url: URL) async throws {
            p.play(url)
            for _ in 0..<50 where p.subtitleNames.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(p.subtitleNames.isEmpty)
        }
        try await load(first)
        XCTAssertNil(p.selectedSubtitle)
        p.selectSubtitle(1)
        XCTAssertEqual(p.selectedSubtitle, 1)
        try await load(next)
        XCTAssertEqual(p.selectedSubtitle, 0)
        try await load(other)
        XCTAssertNil(p.selectedSubtitle)
        try await load(next)
        XCTAssertEqual(p.selectedSubtitle, 0)
        let restored = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        XCTAssertEqual(restored.subtitleLanguage.lowercased(), "zh-cn")
        let saved = String(describing:prefs.persistentDomain(forName:suite))
        XCTAssertFalse(saved.contains("PrivateLabel") || saved.contains(".m3u8"))
        p.selectSubtitle(nil)
        try await load(first)
        XCTAssertNil(p.selectedSubtitle)
        p.selectAutomaticSubtitle()
        XCTAssertEqual(p.subtitleLanguage,"auto")
        XCTAssertNotNil(p.selectedSubtitle)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testSubtitleStyleChangesInPlaceAndFollowsUserAcrossPlayers() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let suite = "qs-tests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let p = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        defer { p.stop() }
        XCTAssertTrue(p.subtitleBackground)
        XCTAssertEqual(p.subtitleScale, 1)
        p.play(media.url)
        let item = try XCTUnwrap(p.player.currentItem)
        p.subtitleScale = 1.25
        p.subtitleBackground = false
        p.subtitleScale = .infinity
        XCTAssertTrue(p.player.currentItem === item)
        let style = try XCTUnwrap(item.textStyleRules?.first?.textMarkupAttributes)
        XCTAssertEqual(style[kCMTextMarkupAttribute_RelativeFontSize as String] as? Double,125)
        XCTAssertEqual(style[kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String] as? [Double],[0,0,0,0])
        let other = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        XCTAssertFalse(other.subtitleBackground)
        XCTAssertEqual(other.subtitleScale,1.25)
        p.play(media.url)
        let replacement = try XCTUnwrap(p.player.currentItem?.textStyleRules?.first?.textMarkupAttributes)
        XCTAssertEqual(replacement[kCMTextMarkupAttribute_RelativeFontSize as String] as? Double,125)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testFCUPUsesOrderedMasterWithoutBitrateCapAndHonorsManualSelection() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let body = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180
            media.m3u8

            """
        try Data(body.utf8).write(to: media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player:p.player)
        defer { p.stop(); layer.player=nil }
        p.muted = true
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        let item = try XCTUnwrap(p.player.currentItem)
        XCTAssertTrue(item.startsOnFirstEligibleVariant)
        XCTAssertTrue((8...15).contains(item.preferredForwardBufferDuration))
        XCTAssertEqual(item.preferredPeakBitRate,0)
        XCTAssertEqual(item.preferredMaximumResolution,.zero)
        XCTAssertTrue(p.muted)
        XCTAssertNil(p.selectedHeight)
        for _ in 0..<90 where p.position < 0.5 { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertEqual(item.preferredPeakBitRate,0)
        XCTAssertEqual(item.preferredMaximumResolution,.zero)
        XCTAssertTrue(p.position>0 && p.muted)
        // A transport stall can leave AVPlayer paused even without a remote pause.
        p.player.pause()
        let held = p.position
        for _ in 0..<80 where p.position < held + 0.2 { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertGreaterThan(p.position, held + 0.1)
        p.pause()
        let paused = p.position
        try await Task.sleep(for:.milliseconds(2400))
        XCTAssertEqual(p.position,paused,accuracy:0.1)
        XCTAssertFalse(p.isPlaying)
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        let second = try XCTUnwrap(p.player.currentItem)
        for _ in 0..<40 where p.heights.isEmpty { try await Task.sleep(for:.milliseconds(50)) }
        p.selectHeight(180)
        XCTAssertEqual(second.preferredMaximumResolution.height,180)
        XCTAssertEqual(second.preferredPeakBitRate,0)
        try await Task.sleep(for:.milliseconds(1400))
        XCTAssertEqual(second.preferredMaximumResolution.height,180)
        XCTAssertEqual(p.selectedHeight,180)
        p.play(media.url)
        let ordinary = try XCTUnwrap(p.player.currentItem)
        XCTAssertFalse(ordinary.startsOnFirstEligibleVariant)
        XCTAssertEqual(ordinary.preferredForwardBufferDuration,0)
        XCTAssertEqual(ordinary.preferredPeakBitRate,0)
        XCTAssertEqual(ordinary.preferredMaximumResolution,.zero)
        XCTAssertNil(p.selectedHeight)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testFCUPEarlySeekAndBufferEventsStopWithSession() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        try FileManager.default.copyItem(at: media.directory.appendingPathComponent("media.m3u8"),
                                         to: media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        let p = ReceiverPlayer(allowLoopback:true)
        let layer = AVPlayerLayer(player:p.player)
        defer { p.stop(); layer.player=nil }
        var events = [(Double,Bool,Bool)]()
        p.onChange = { [weak p] in
            if let p { events.append((p.reportPosition,p.isReady,p.isBuffering)) }
        }
        XCTAssertFalse(p.isReady || p.isBuffering)
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        p.seek(2)
        p.seek(6)
        XCTAssertEqual(p.reportPosition,6,accuracy:0.1)
        XCTAssertTrue(events.contains { !$0.1 && $0.2 })
        for _ in 0..<70 where !p.isReady || p.isBuffering || p.position < 6 {
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertTrue(p.isReady)
        XCTAssertFalse(p.isBuffering)
        XCTAssertGreaterThanOrEqual(p.position,6)
        XCTAssertLessThan(p.position,8)
        let count = events.count
        try await Task.sleep(for:.milliseconds(1220))
        XCTAssertGreaterThanOrEqual(events.count,count+2)
        XCTAssertGreaterThan(events.last?.0 ?? 0, 6.5)
        p.pause()
        XCTAssertFalse(p.isBuffering)
        p.stop()
        XCTAssertFalse(p.isReady || p.isBuffering)
        XCTAssertEqual(p.reportPosition,0)
        let stopped = events.count
        try await Task.sleep(for:.milliseconds(650))
        XCTAssertEqual(events.count,stopped)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testFCUPRendersFullHDWithLowRenditionAvailableAndNoForcedLimit() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let ffmpeg = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg","/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile))
        let encoder = Process()
        encoder.currentDirectoryURL = media.directory
        encoder.executableURL = URL(fileURLWithPath: ffmpeg)
        encoder.arguments = ["-v","error","-f","lavfi","-i","testsrc2=size=1920x1080:rate=15:duration=12","-an",
            "-c:v","libx264","-preset","ultrafast","-b:v","3000k","-g","15","-hls_time","1","-hls_list_size","0","hd.m3u8"]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus,0)
        let manifest = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
            hd.m3u8
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180
            media.m3u8

            """
        try Data(manifest.utf8).write(to: media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        let p = ReceiverPlayer(allowLoopback:true)
        p.muted = true
        let layer = AVPlayerLayer(player:p.player)
        layer.frame = CGRect(x:0,y:0,width:1920,height:1080)
        defer { p.stop(); layer.player = nil }
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        let item = try XCTUnwrap(p.player.currentItem)
        for _ in 0..<120 where !layer.isReadyForDisplay || p.position < 1.5 {
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertTrue(layer.isReadyForDisplay)
        XCTAssertEqual(item.presentationSize,CGSize(width:1920,height:1080))
        XCTAssertEqual(p.heights,[1080,180])
        XCTAssertGreaterThan(p.position,1)
        XCTAssertGreaterThan(p.bufferedSeconds,0)
        XCTAssertFalse(p.isBuffering)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testFCUPVP9OnlyUHDOnCapableMac() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let ffmpeg = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg","/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile))
        let encoder = Process()
        encoder.currentDirectoryURL = media.directory
        encoder.executableURL = URL(fileURLWithPath:ffmpeg)
        encoder.arguments = ["-v","error","-f","lavfi","-i","color=blue:size=3840x2160:rate=15:duration=6",
            "-an","-c:v","libvpx-vp9","-deadline","realtime","-cpu-used","8","-threads","6","-row-mt","1",
            "-tile-columns","2","-b:v","2M","-g","15","-hls_time","1","-hls_list_size","0","-hls_segment_type","fmp4","vp.m3u8"]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus,0)
        let manifest = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=3840x2160,CODECS="vp09.00.51.08"
            vp.m3u8

            """
        try Data(manifest.utf8).write(to:media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        let p = ReceiverPlayer(allowLoopback:true)
        let layer = AVPlayerLayer(player:p.player)
        layer.frame = CGRect(x:0,y:0,width:3840,height:2160)
        defer { p.stop(); layer.player = nil }
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        let item = try XCTUnwrap(p.player.currentItem)
        for _ in 0..<120 where p.isActive && (!layer.isReadyForDisplay || p.position < 1) {
            try await Task.sleep(for:.milliseconds(50))
        }
        if !layer.isReadyForDisplay {
            // A genuinely unsupported Mac may only have the AVC ladder.
            // Probing after the attempt avoids masking missing registration.
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
            try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9), "VP9 decoder unavailable")
        }
        XCTAssertTrue(layer.isReadyForDisplay,String(describing:item.error))
        XCTAssertEqual(item.presentationSize.height,2160)
        XCTAssertGreaterThan(p.position,0.5)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testAirPlaySurfaceRetainsPictureOverHLSSizeChangeAndClearsOnStop() async throws {
        let media = try LocalMedia(color:"red")
        defer { media.finish() }
        let ffmpeg = try XCTUnwrap(["/opt/homebrew/bin/ffmpeg","/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile))
        let encoder = Process()
        encoder.currentDirectoryURL = media.directory
        encoder.executableURL = URL(fileURLWithPath:ffmpeg)
        encoder.arguments = ["-v","error","-f","lavfi","-i","color=blue:size=1920x1080:rate=24:duration=5",
            "-an","-c:v","libx264","-preset","ultrafast","-g","24","-hls_time","1","-hls_list_size","0","hd.m3u8"]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus,0)
        let body = """
            #EXTM3U
            #EXT-X-VERSION:3
            #EXT-X-TARGETDURATION:1
            #EXT-X-MEDIA-SEQUENCE:0
            #EXTINF:1,
            media0.ts
            #EXTINF:1,
            media1.ts
            #EXT-X-DISCONTINUITY
            #EXTINF:1,
            hd0.ts
            #EXTINF:1,
            hd1.ts
            #EXTINF:1,
            hd2.ts
            #EXTINF:1,
            hd3.ts
            #EXTINF:1,
            hd4.ts
            #EXT-X-ENDLIST

            """
        try Data(body.utf8).write(to: media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        let p = ReceiverPlayer(allowLoopback:true)
        let output = ReceiverWindow(present:false)
        p.onStart = { [weak p] in output.show(player:p?.player,fullscreen:false,continuousVideo:true) }
        p.onEnd = { output.hide() }
        defer { p.stop(); output.hide() }
        XCTAssertTrue(p.playAirPlayPlaylist(url,port:port))
        let item = try XCTUnwrap(p.player.currentItem)
        let window = try XCTUnwrap(output.window)
        let view = try XCTUnwrap(window.contentView)
        var sizes = Set<Int>()
        let surface = try XCTUnwrap(view.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first)
        let preview = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "VideoStartupBackground" })
        XCTAssertGreaterThan(preview.zPosition, surface.zPosition)
        // The renderer only permits pixel inspection at rate zero. These
        // samples use displayImmediately, independent of the layer timebase.
        var timebase: CMTimebase?
        XCTAssertEqual(CMTimebaseCreateWithSourceClock(allocator:kCFAllocatorDefault,
            sourceClock:CMClockGetHostTimeClock(), timebaseOut:&timebase),noErr)
        surface.controlTimebase = timebase
        window.setFrameOrigin(NSPoint(x:-50000,y:-50000))
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        let ci = CIContext()
        var colors = Set<String>()
        var blank = 0
        var missing = 0
        for _ in 0..<320 where p.isActive && p.position < 4 {
            try await Task.sleep(for:.milliseconds(20))
            if let size = output.pictureSize { sizes.insert(Int(size.height)) }
            else if !sizes.isEmpty { missing += 1 }
            XCTAssertTrue(window.contentView === view)
            if #available(macOS 14.4, *) {
                if let pixel = surface.sampleBufferRenderer.displayedPixelBuffer(), !surface.isHidden {
                    let frame = CIImage(cvPixelBuffer:pixel)
                    var rgba = [UInt8](repeating:0,count:4)
                    ci.render(frame, toBitmap:&rgba, rowBytes:4,
                        bounds:CGRect(x:frame.extent.midX,y:frame.extent.midY,width:1,height:1),
                        format:.RGBA8,colorSpace:CGColorSpaceCreateDeviceRGB())
                    if rgba[0] > 150 { colors.insert("red") }
                    else if rgba[2] > 150 { colors.insert("blue") }
                    else { blank += 1 }
                } else if !colors.isEmpty { blank += 1 }
            }
        }
        if #available(macOS 14.4, *) {
            XCTAssertEqual(colors,["red","blue"])
            XCTAssertEqual(blank,0)
        }
        XCTAssertEqual(sizes,[180,1080])
        XCTAssertNil(preview.superlayer)
        XCTAssertNil(preview.contents)
        XCTAssertEqual(missing,0)
        XCTAssertGreaterThan(p.position,3)
        p.stop()
        XCTAssertNil(output.pictureSize)
        XCTAssertFalse(item.outputs.contains { $0 is AVPlayerItemVideoOutput })
        XCTAssertNil(output.window)
    }
}

extension ReceiverPlayerTests {
    @MainActor
    func testSubtitleFontsAndEffectsApplyImmediatelyAndSurviveNewItems() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let suite = "qs-subtitle-font-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let receiver = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        defer { receiver.stop() }
        XCTAssertEqual(receiver.subtitleFont, .automatic)
        XCTAssertEqual(receiver.subtitleEffect, .default)
        receiver.play(media.url)
        receiver.subtitleScale = 1.5
        receiver.subtitleBackground = false
        let item = try XCTUnwrap(receiver.player.currentItem)
        let fonts: [ReceiverPlayer.SubtitleFont: CFString] = [
            .automatic: kCMTextMarkupGenericFontName_Default,
            .sansSerif: kCMTextMarkupGenericFontName_SansSerif,
            .serif: kCMTextMarkupGenericFontName_Serif,
            .monospace: kCMTextMarkupGenericFontName_Monospace
        ]
        let edges: [ReceiverPlayer.SubtitleEffect: CFString] = [
            .default: kCMTextMarkupCharacterEdgeStyle_None,
            .outline: kCMTextMarkupCharacterEdgeStyle_Uniform,
            .shadow: kCMTextMarkupCharacterEdgeStyle_DropShadow,
            .raised: kCMTextMarkupCharacterEdgeStyle_Raised,
            .depressed: kCMTextMarkupCharacterEdgeStyle_Depressed
        ]
        let familyKey = kCMTextMarkupAttribute_GenericFontFamilyName as String
        let edgeKey = kCMTextMarkupAttribute_CharacterEdgeStyle as String
        for font in ReceiverPlayer.SubtitleFont.allCases {
            receiver.subtitleFont = font
            for effect in ReceiverPlayer.SubtitleEffect.allCases {
                receiver.subtitleEffect = effect
                XCTAssertTrue(receiver.player.currentItem === item)
                let attributes = try XCTUnwrap(item.textStyleRules?.first?.textMarkupAttributes)
                XCTAssertEqual(attributes[familyKey] as? String, try XCTUnwrap(fonts[font]) as String)
                XCTAssertEqual(attributes[edgeKey] as? String, try XCTUnwrap(edges[effect]) as String)
                XCTAssertEqual(attributes[kCMTextMarkupAttribute_RelativeFontSize as String] as? Double, 150)
                XCTAssertEqual(attributes[kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String] as? [Double], [0,0,0,0])
            }
        }
        receiver.subtitleFont = .serif
        receiver.subtitleEffect = .shadow
        receiver.stop()
        let next = ReceiverPlayer(allowLoopback: true, preferences: prefs)
        defer { next.stop() }
        XCTAssertEqual(next.subtitleFont, .serif)
        XCTAssertEqual(next.subtitleEffect, .shadow)
        next.play(media.url)
        let restored = try XCTUnwrap(next.player.currentItem?.textStyleRules?.first?.textMarkupAttributes)
        XCTAssertEqual(restored[familyKey] as? String, kCMTextMarkupGenericFontName_Serif as String)
        XCTAssertEqual(restored[edgeKey] as? String, kCMTextMarkupCharacterEdgeStyle_DropShadow as String)
    }
}
