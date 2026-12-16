import XCTest
@testable import QuickScreenKit

final class QuickConnectResolverTests: XCTestCase {
    func testEncodeAndDecodeSpecVector192_168_1_88DefaultPort() throws {
        let code = try QuickConnectResolver.encode(host: "192.168.1.88", port: 9870)
        XCTAssertEqual(code, "000-5CC")

        let endpoint = try QuickConnectResolver.resolve("000-5CC")
        XCTAssertEqual(endpoint, ResolvedEndpoint(host: "192.168.1.88", port: 9870, source: .quickCode))
    }

    func testDecodeNormalizesCrockfordAliasesCaseAndHyphens() throws {
        // 'O'/'o' -> '0', lowercase 'c' -> 'C', missing hyphen and surrounding spaces
        let endpoint = try QuickConnectResolver.resolve("  oo05cc ")
        XCTAssertEqual(endpoint.host, "192.168.1.88")
        XCTAssertEqual(endpoint.port, 9870)
        XCTAssertEqual(endpoint.source, .quickCode)
    }

    func testEncodeAndDecode192_168WithPortOffset() throws {
        let code = try QuickConnectResolver.encode(host: "192.168.1.88", port: 9875)
        XCTAssertEqual(code.count, 7)
        let endpoint = try QuickConnectResolver.resolve(code)
        XCTAssertEqual(endpoint.host, "192.168.1.88")
        XCTAssertEqual(endpoint.port, 9875)
    }

    func testEncodeAndDecodeClass10Subnet() throws {
        // 10.20.3.45 -> subnet_type=1, ip_payload=0x14032D, payload26=0x0114032D
        // nibbles: 0, 1, 1, 4, 0, 3, 2, D -> 1^1^4^0^3^2^13 = 0^4^3^2^13 = 7^2^13 = 5^13 = 8
        // val30 = (0x0114032D << 4) | 0x8 = 0x114032D8
        let code = try QuickConnectResolver.encode(host: "10.20.3.45", port: 9870)
        let endpoint = try QuickConnectResolver.resolve(code)
        XCTAssertEqual(endpoint.host, "10.20.3.45")
        XCTAssertEqual(endpoint.port, 9870)
    }

    func testEncodeAndDecodeClass172_16To31Subnet() throws {
        let code = try QuickConnectResolver.encode(host: "172.24.9.100", port: 9870)
        let endpoint = try QuickConnectResolver.resolve(code)
        XCTAssertEqual(endpoint.host, "172.24.9.100")
        XCTAssertEqual(endpoint.port, 9870)
    }

    func testRejectsCorruptedChecksum() {
        // Flip last character of "000-5CC" -> "000-5CD"
        XCTAssertThrowsError(try QuickConnectResolver.resolve("000-5CD")) { error in
            XCTAssertEqual(error as? QuickConnectError, .checksumMismatch)
        }
    }

    func testRejectsNonPrivateIpOnEncode() {
        XCTAssertThrowsError(try QuickConnectResolver.encode(host: "8.8.8.8", port: 9870)) { error in
            XCTAssertEqual(error as? QuickConnectError, .unsupportedSubnet)
        }
    }

    func testResolvesDirectIPv4AndHostPort() throws {
        let bareIP = try QuickConnectResolver.resolve("192.168.1.88")
        XCTAssertEqual(bareIP, ResolvedEndpoint(host: "192.168.1.88", port: 9870, source: .directAddress))

        let hostPort = try QuickConnectResolver.resolve("10.20.3.45:9899")
        XCTAssertEqual(hostPort, ResolvedEndpoint(host: "10.20.3.45", port: 9899, source: .directAddress))
    }

    func testRejectsMalformedInputs() {
        XCTAssertThrowsError(try QuickConnectResolver.resolve(""))
        XCTAssertThrowsError(try QuickConnectResolver.resolve("192.168.999.1"))
        XCTAssertThrowsError(try QuickConnectResolver.resolve("192.168.1.1:0"))
        XCTAssertThrowsError(try QuickConnectResolver.resolve("192.168.1.1:70000"))
        XCTAssertThrowsError(try QuickConnectResolver.resolve("ABC-12"))
    }
}
