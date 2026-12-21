import AppKit
import VideoToolbox
import XCTest
@testable import QuickScreenSystem

@MainActor
final class ReceiverSystemMetricsTests: XCTestCase {
    func testNetworkUsesOnlyExactBoundInterfaceAddresses() {
        let metrics = ReceiverSystemMetrics()
        XCTAssertEqual(metrics.lines(window: nil, host: "127.0.0.1")[3], "本机回环 | IP 127.0.0.1")
        XCTAssertEqual(metrics.lines(window: nil, host: "::1")[3], "本机回环 | IP ::1")
        for host in ["", "203.0.113.253", "127.0.0.1\nclient", "private-device", "127.0.0.1\u{0}data"] {
            XCTAssertEqual(metrics.lines(window: nil, host: host)[3], "网络未连接 | IP --")
        }
    }

    func testStandbyLinkUsesAndroidTVLabelsAndKeepsPrivateRadioDetailsOut() {
        XCTAssertEqual(ReceiverLink.lan.standby(publicSSID: "Private"), "局域网已连接")
        XCTAssertEqual(ReceiverLink.ethernet.standby(publicSSID: "Private"), "有线网络已连接")
        let wireless = ReceiverLink.wifi(band: "5G", signal: -46, speed: 1200)
        XCTAssertEqual(wireless.standby(publicSSID: nil), "Wi-Fi 已连接 (5G)")
        XCTAssertEqual(wireless.standby(publicSSID: "  Guest  "), "Wi-Fi: Guest (5G)")
        XCTAssertEqual(wireless.diagnostics, "Wi-Fi (5GHz · -46dBm · 1200Mbps)")
        let unknown = ReceiverLink.wifi(band: nil, signal: nil, speed: nil)
        XCTAssertEqual(unknown.standby(publicSSID: nil), "Wi-Fi 已连接")
        XCTAssertEqual(unknown.standby(publicSSID: "Guest"), "Wi-Fi: Guest")
    }

    func testDisplayMeasuresBackingPixelsAndOnlyDescribesVisibleWallpaper() throws {
        let metrics = ReceiverSystemMetrics()
        let display = ReceiverWindow(present: false)
        defer { display.hide() }
        display.standby(name: "No names in telemetry", code: "", host: "", fullscreen: false, wallpaper: nil)
        let window = try XCTUnwrap(display.window)
        let page = try XCTUnwrap(window.contentView)
        let poster = try XCTUnwrap(page.layer?.sublayers?.first { $0.name == "WallpaperSurface" })
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let sample = CALayer()
        sample.contents = context.makeImage()
        poster.addSublayer(sample)
        poster.isHidden = false
        let text = metrics.lines(window: window, host: "")[0]
        let pixels = page.convertToBacking(page.bounds).size
        XCTAssertTrue(text.contains("Hz"))
        XCTAssertTrue(text.contains("UI \(Int(pixels.width))×\(Int(pixels.height))"))
        XCTAssertTrue(text.contains("壁纸解码 320×160"))
        XCTAssertTrue(text.contains("SDR"))
        XCTAssertFalse(text.contains("No names"))
        poster.isHidden = true
        XCTAssertFalse(metrics.lines(window: window, host: "")[0].contains("壁纸解码"))
    }

    func testCPUReportsHostAndProcessDeltasAndRetainsValuesAcrossImmediateRefreshes() async throws {
        let metrics = ReceiverSystemMetrics()
        XCTAssertTrue(metrics.lines(window: nil, host: "")[4].contains("采样中"))
        var cpu = ""
        for _ in 0..<12 where !cpu.contains("系统 ") {
            try await Task.sleep(for: .milliseconds(150))
            cpu = metrics.lines(window: nil, host: "")[4]
        }
        XCTAssertTrue(cpu.contains("系统 "))
        XCTAssertTrue(cpu.contains("应用 "))
        XCTAssertTrue(cpu.contains("热状态"))
        XCTAssertEqual(cpu.filter { $0 == "%" }.count, 2)
        XCTAssertEqual(cpu, metrics.lines(window: nil, host: "")[4])
        // Darwin may return the same host counters for two adjacent reads.
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertTrue(metrics.lines(window: nil, host: "")[4].contains("系统 "))
        }
    }

    func testSevenDeviceFieldsUseLocalDataOnlyAndNeverEchoHostnames() throws {
        let metrics = ReceiverSystemMetrics()
        let rows = metrics.lines(window: nil, host: "private-customer.local")
        XCTAssertEqual(rows.count, 7)
        XCTAssertFalse(rows.joined().contains("private-customer"))
        XCTAssertTrue(rows.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(rows[1].contains("Apple"))
        XCTAssertTrue(rows[2].contains("macOS"))
        XCTAssertTrue(rows[2].contains("\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)."))
        XCTAssertTrue(rows[3].contains("IP --"))
        XCTAssertTrue(rows[4].contains("\(ProcessInfo.processInfo.activeProcessorCount)核"))
        XCTAssertTrue(rows[5].contains("/\(ProcessInfo.processInfo.physicalMemory / 1_048_576) MB"))
        XCTAssertTrue(rows[5].contains("可用"))
        XCTAssertTrue(rows[5].contains("应用"))
        XCTAssertTrue(rows[6].contains("VideoToolbox"))
        // ReceiverPlayer unconditionally registers Apple's supplemental VP9
        // decoder. The inventory must be accurate even before first playback.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        for (codec, label) in [(kCMVideoCodecType_HEVC, "H.265"), (kCMVideoCodecType_H264, "H.264"),
                               (kCMVideoCodecType_VP9, "VP9"), (kCMVideoCodecType_AV1, "AV1")] {
            XCTAssertEqual(rows[6].contains(label), VTIsHardwareDecodeSupported(codec))
        }
    }
}
