import Foundation
import CoreBridge
import CoreVideo
import QuickScreenKit

public struct QualityReport: Decodable, Sendable {
    public let summary: String
    public let detail: String
    public let suggestedHeight: Int?
    public let suggestedFps: Int?
    public let canTest: Bool
    public let requiresPin: Bool
    public let identityMismatch: Bool
    public let localOnly: Bool
    public let reachable: Bool
    public let verifiedFingerprint: String?
}

private final class TestFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var config = Data()
    private var data = Data()
    func append(_ frame: EncodedVideoFrame) {
        lock.withLock {
            if frame.isCodecConfig { config = frame.annexBData; return }
            let access = (frame.isKeyFrame ? config : Data()) + frame.annexBData
            var count = UInt32(access.count).bigEndian
            withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
            data.append(access)
        }
    }
    var result: Data { lock.withLock { data } }
}

public enum QualityBridge {
    // Only generated NV12 planes, no capture framework, display enumeration or microphone.
    static func sample() throws -> Data {
        let frames = TestFrames()
        let encoder = try VideoToolboxEncoder(width: 1280, height: 720, fps: 30, codec: .h264,
                                               bitrateKbps: 4000) { frames.append($0) }
        defer { encoder.invalidate() }
        for i in 0..<60 {
            try Task.checkCancellation()
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer,
                  CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                throw VideoEncoderError.encodingFailed(status)
            }
            for plane in 0...1 {
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
                memset(base, plane == 0 ? 36 : 128, stride * CVPixelBufferGetHeightOfPlane(buffer, plane))
                if plane == 0 {
                    for y in 220..<460 { memset(base + y * stride + i * 16, 210, 240) }
                    for bit in 0..<6 where (i >> bit) & 1 == 1 {
                        for y in 40..<72 { memset(base + y * stride + bit * 48, 230, 32) }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            if i % 15 == 0 { encoder.requestKeyFrame() }
            try encoder.encode(pixelBuffer: buffer, ptsMs: UInt32(i * 1000 / 30))
        }
        encoder.flush()
        return frames.result
    }

    private static func decode(_ data: Data) throws -> QualityReport {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(QualityReport.self, from: data)
    }

    public static func check(_ device: DiscoveredDevice, full: Bool, pin: String = "", fingerprint: String = "") async throws -> QualityReport {
        let id = UInt32.random(in: 1...UInt32.max)
        let input: [String: Any] = ["action": full ? "full" : "quick", "host": device.host,
            "port": device.port, "web_port": device.webPort ?? 9980, "device_id": device.id,
            "pin": pin, "fingerprint": fingerprint, "max_res": device.maxResolution, "run_id": id]
        let request = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        let task = Task.detached {
            let start = DispatchTime.now().uptimeNanoseconds
            let frames = full ? (try? sample()) ?? Data() : Data()
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            try Task.checkCancellation()
            let data = try QualityFFI.run(request, frames: frames, elapsed: elapsed)
            try Task.checkCancellation()
            return try decode(data)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            _ = try? QualityFFI.run(#"{"action":"cancel","run_id":\#(id)}"#)
        }
    }

    public static func server(_ action: String) -> String {
        guard let data = try? JSONEncoder().encode(["action": action]),
              let report = try? decode(QualityFFI.run(String(decoding: data, as: UTF8.self))) else {
            return "接收服务不可用"
        }
        return report.summary
    }
}
