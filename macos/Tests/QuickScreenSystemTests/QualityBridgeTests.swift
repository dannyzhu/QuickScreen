import Foundation
import QuickScreenKit
import XCTest
@testable import QuickScreenSystem

final class QualityBridgeTests: XCTestCase {
    func testSyntheticSampleHasDecodableAccessUnits() throws {
        let data = try QualityBridge.sample()
        var offset = 0
        var units = 0
        var parameterSets = Set<UInt8>()
        while offset < data.count {
            guard data.count - offset >= 4 else { return XCTFail("truncated frame length") }
            let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard length > 4, data.count - offset >= length else { return XCTFail("invalid access unit") }
            let unit = data[offset..<(offset + length)]
            let delimiter = Data([0, 0, 0, 1])
            XCTAssertTrue(unit.starts(with: delimiter))
            var cursor = offset
            while let marker = data.range(of: delimiter, in: cursor..<(offset + length)),
                  marker.upperBound < offset + length {
                parameterSets.insert(data[marker.upperBound] & 31)
                cursor = marker.upperBound + 1
            }
            offset += length
            units += 1
        }
        XCTAssertEqual(units, 60)
        XCTAssertTrue(parameterSets.isSuperset(of: [7, 8, 5]), "missing SPS, PPS or IDR")
    }

    private struct Bootstrap: Decodable {
        let device_id: String
        let lan_ip: String
        let web_port: UInt16
        let control_port: UInt16
        let max_res: String
        let diagnostics_supported: Bool?
        let diagnostics_v1: Bool?
        let cast_state: String
    }

    /// QS_QUALITY_TV=192.168.1.88 [QS_QUALITY_FULL=1] swift test --filter QualityBridgeTests
    @MainActor
    func testOptInTelevision() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["QS_QUALITY_TV"], !host.isEmpty else {
            throw XCTSkip("QS_QUALITY_TV not set")
        }
        let port = try XCTUnwrap(UInt16(env["QS_QUALITY_WEB_PORT"] ?? "9980"))
        let url = try XCTUnwrap(URL(string: "http://\(host):\(port)/api/v1/bootstrap"))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else {
            return XCTFail("bootstrap unavailable")
        }
        let info = try JSONDecoder().decode(Bootstrap.self, from: data)
        guard !info.device_id.isEmpty, info.lan_ip == host, info.web_port == port else {
            return XCTFail("bootstrap identity or endpoint mismatch")
        }
        let device = DiscoveredDevice(
            id: info.device_id, roomName: "", host: info.lan_ip, port: info.control_port,
            webPort: info.web_port, maxResolution: info.max_res
        )
        let quick = try await QualityBridge.check(device, full: false)
        print("快速检测　\(quick.summary) · \(quick.detail)")
        XCTAssertTrue(quick.reachable)
        XCTAssertNil(quick.suggestedHeight)
        XCTAssertFalse(quick.identityMismatch)
        if info.diagnostics_supported != true {
            XCTAssertTrue(quick.localOnly)
        }
        guard env["QS_QUALITY_FULL"] == "1" else { return }
        guard info.cast_state == "IDLE", info.diagnostics_v1 == true, quick.canTest, !quick.localOnly,
              let fingerprint = quick.verifiedFingerprint, fingerprint.count == 64 else {
            return XCTFail("full check requires an available verified diagnostics receiver")
        }
        let pin = env["QS_QUALITY_PIN"] ?? ""
        if quick.requiresPin && pin.isEmpty { return XCTFail("set QS_QUALITY_PIN for this receiver") }
        let report = try await QualityBridge.check(device, full: true, pin: pin, fingerprint: fingerprint)
        print("完整检测　\(report.summary) · \(report.detail)")
        XCTAssertTrue(report.reachable)
        XCTAssertTrue(report.verifiedFingerprint == fingerprint)
        for metric in ["UDP", "Mbps", "丢包", "抖动", "H.264", "离屏", "/60"] {
            XCTAssertTrue(report.detail.contains(metric), "missing \(metric)")
        }
    }
}
