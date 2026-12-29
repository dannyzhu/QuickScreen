import AppKit
import CoreBridge
import CoreGraphics
import CoreVideo
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

/// Exercises the real virtual display, codec, encrypted Direct and receiver without reading a desktop.
private final class PatternSource: ScreenCapturing, @unchecked Sendable {
    func startCapture(target: CaptureTarget, width: Int, height: Int, fps: Int, codec: VideoCodec,
                      onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
                      onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?) async throws {
        let encoder = try VideoToolboxEncoder(width:width,height:height,fps:fps,codec:codec,onFrame:onFrame)
        defer { encoder.invalidate() }
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        for plane in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane)!, plane == 0 ? 160 : 128,
                   CVPixelBufferGetHeightOfPlane(image, plane) * CVPixelBufferGetBytesPerRowOfPlane(image, plane))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        for _ in 0..<6 {
            try encoder.encode(pixelBuffer:image, ptsMs:UInt32(truncatingIfNeeded:DispatchTime.now().uptimeNanoseconds / 1_000_000))
            try await Task.sleep(for: .milliseconds(34))
        }
        encoder.flush()
    }
    func requestKeyFrame() {}
    func stopCapture() async {}
}

@MainActor final class MatchedDesktopTests: XCTestCase {
    private func prepareWindowServer() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_MATCH_DISPLAYS"] == "1")
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let event = app.nextEvent(matching:.any, until:Date().addingTimeInterval(0.05), inMode:.default, dequeue:true) {
            app.sendEvent(event)
        }
    }

    func testMatchedRetinaAndNativeModesInWindowServer() throws {
        try prepareWindowServer()
        let manager = VirtualDisplayManager()
        defer { manager.destroyDisplay() }
        let target = try XCTUnwrap(DisplayTarget(hint: "5120x2880@60"))
        let first = try XCTUnwrap(target.fit(scalePercent: 200))
        let handle = try manager.createDisplay(forDeviceID: "retina-test", name: "HiDPI Test", preset: first.preset)
        for (scale, width, height, density) in [(200, 2560, 1440, 2), (150, 3413, 1920, 2),
                                                (100, 5120, 2880, 1), (200, 2560, 1440, 2)] {
            let fit = try XCTUnwrap(target.fit(scalePercent: scale))
            if manager.activeDisplay?.preset != fit.preset { try manager.updatePreset(fit.preset) }
            let actual = try XCTUnwrap(CGDisplayCopyDisplayMode(handle.displayID))
            XCTAssertEqual([actual.width, actual.height], [width, height])
            XCTAssertEqual([actual.pixelWidth, actual.pixelHeight], [width * density, height * density])
            XCTAssertEqual([fit.width, fit.height], [5120, 2880])
        }
    }

    func testTwoPhysicalOutputsRoundTripSyntheticImages() async throws {
        try prepareWindowServer()
        try await roundTrip()
    }

    func testNativePixelsOverDirect() async throws {
        try prepareWindowServer()
        for (w,h) in [(5120,2880),(6016,3384),(5120,1440),(2880,5120),(7680,4320),(8192,4320)] {
            try await roundTrip(target: DisplayTarget(id:"monitor", width:w, height:h,
                logicalWidth:w/2, logicalHeight:h/2, hz:60))
        }
    }

    private func roundTrip(target: DisplayTarget? = nil) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let receiver = MacReceivingSession(directory:root, display:ReceiverWindow(present:false))
        defer { receiver.stop(); try? FileManager.default.removeItem(at: root) }
        if let target {
            let first = try XCTUnwrap(receiver.monitors.first)
            receiver.readMonitors = {
                [ReceiverMonitor(number: first.number, name: "Test", frame: first.frame, target: target)]
            }
        }
        var prefs = receiver.service.settings
        prefs.allowDisplaySelection = true
        prefs.airPlay = false
        prefs.dlna = false
        try receiver.service.save(prefs)
        try receiver.start(host:"127.0.0.1", port:0)
        let certs = TrustedDeviceCertStore(storageURL:root.appendingPathComponent("trust"))
        let manager = VirtualDisplayManager()
        let sender = CastController(virtualDisplay:manager, screenCapturer:PatternSource(),
            audioCapturer:SystemAudioTapEngine(), transport:RustCoreCastTransport(certStore:certs), certStore:certs)
        await sender.connect(to:try XCTUnwrap(receiver.service.endpoint))
        defer { manager.destroyDisplay() }
        let current = try XCTUnwrap(sender.remoteDisplay?.current, sender.lastError ?? "")
        if let target {
            XCTAssertEqual(current, target)
            XCTAssertEqual(receiver.service.endpoint?.maxResolution, "\(target.width)x\(target.height)@60")
        }
        func check(_ output: DisplayTarget) async throws {
            let fit = try XCTUnwrap(output.fit())
            let expected = CGSize(width:fit.width,height:fit.height)
            for _ in 0..<150 where receiver.display.pictureSize != expected || sender.remoteDisplay?.current != output {
                try await Task.sleep(for:.milliseconds(30))
            }
            XCTAssertEqual(manager.activeDisplay?.preset, fit.preset, sender.lastError ?? "")
            XCTAssertEqual(receiver.display.pictureSize, expected, sender.lastError ?? "")
            XCTAssertEqual(receiver.service.width, fit.width)
            XCTAssertEqual(receiver.service.height, fit.height)
        }
        try await check(current)
        if let other = sender.remoteDisplay?.choices.first(where: { $0.id != current.id }) {
            await sender.selectRemoteDisplay(other.id)
            try await check(other)
        }
        await sender.disconnect()
    }
}
