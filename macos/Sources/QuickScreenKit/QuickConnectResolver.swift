import Foundation

public enum QuickScreenDefaults {
    public static let controlPort: UInt16 = 9870
    public static let mediaUDPPort: UInt16 = 9871
    public static let bonjourServiceType = "_quickscreen._tcp"
    public static let reconnectGraceSeconds: Int = 15
}

public enum EndpointSource: String, Sendable, Equatable, Codable {
    case quickCode
    case directAddress
    case bonjour
}

public struct ResolvedEndpoint: Sendable, Equatable, Hashable, Codable {
    public let host: String
    public let port: UInt16
    public let source: EndpointSource

    public init(host: String, port: UInt16, source: EndpointSource) {
        self.host = host
        self.port = port
        self.source = source
    }
}

public enum QuickConnectError: Error, Sendable, Equatable, LocalizedError {
    case emptyInput
    case invalidCodeLength
    case invalidCharacter(Character)
    case checksumMismatch
    case unsupportedSubnet
    case portOutOfRange
    case invalidAddress

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "Please enter a 6-character Quick-Connect Code or IP address."
        case .invalidCodeLength:
            return "Quick-Connect Code must contain exactly 6 characters."
        case .invalidCharacter(let ch):
            return "Invalid Quick-Connect character '\(ch)'."
        case .checksumMismatch:
            return "Quick-Connect Code checksum failed. Check for typos."
        case .unsupportedSubnet:
            return "Only private LAN IPv4 addresses (192.168.x.x, 10.x.x.x, 172.16-31.x.x) can be encoded."
        case .portOutOfRange:
            return "Port is outside the encodable range for this subnet."
        case .invalidAddress:
            return "Invalid IPv4 address or port."
        }
    }
}

public enum QuickConnectResolver {
    private static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    private static func decodeChar(_ ch: Character) throws -> UInt32 {
        let normalized: Character
        switch ch {
        case "O", "o": normalized = "0"
        case "I", "i", "L", "l": normalized = "1"
        default: normalized = Character(ch.uppercased())
        }
        guard let idx = alphabet.firstIndex(of: normalized) else {
            throw QuickConnectError.invalidCharacter(ch)
        }
        return UInt32(idx)
    }

    private static func checksum4(for payload26: UInt32) -> UInt32 {
        var xor: UInt32 = 0
        for shift in stride(from: 0, through: 24, by: 4) {
            xor ^= (payload26 >> shift) & 0xF
        }
        return xor & 0xF
    }

    public static func parseIPv4Octets(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let val = UInt8(part) else {
                return nil
            }
            // Reject leading zeros like "01" except "0"
            if part.count > 1 && part.first == "0" {
                return nil
            }
            octets.append(val)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }

    public static func encode(host: String, port: UInt16 = QuickScreenDefaults.controlPort) throws -> String {
        guard let (o0, o1, o2, o3) = parseIPv4Octets(host.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw QuickConnectError.invalidAddress
        }

        let subnetType: UInt32
        let ipPayload24: UInt32

        if o0 == 192 && o1 == 168 {
            let delta = Int(port) - Int(QuickScreenDefaults.controlPort)
            guard delta >= 0 && delta <= 255 else {
                throw QuickConnectError.portOutOfRange
            }
            subnetType = 0
            ipPayload24 = (UInt32(delta) << 16) | (UInt32(o2) << 8) | UInt32(o3)
        } else if o0 == 10 {
            guard port == QuickScreenDefaults.controlPort else {
                throw QuickConnectError.portOutOfRange
            }
            subnetType = 1
            ipPayload24 = (UInt32(o1) << 16) | (UInt32(o2) << 8) | UInt32(o3)
        } else if o0 == 172 && (16...31).contains(o1) {
            guard port == QuickScreenDefaults.controlPort else {
                throw QuickConnectError.portOutOfRange
            }
            subnetType = 2
            let x = UInt32(o1 - 16)
            ipPayload24 = (x << 16) | (UInt32(o2) << 8) | UInt32(o3)
        } else {
            throw QuickConnectError.unsupportedSubnet
        }

        let payload26 = (subnetType << 24) | ipPayload24
        let crc = checksum4(for: payload26)
        let val30 = (payload26 << 4) | crc

        var chars: [Character] = []
        chars.reserveCapacity(7)
        for i in 0..<6 {
            let shift = 25 - (i * 5)
            let idx = Int((val30 >> shift) & 0x1F)
            chars.append(alphabet[idx])
            if i == 2 {
                chars.append("-")
            }
        }
        return String(chars)
    }

    public static func decodeCode(_ rawCode: String) throws -> ResolvedEndpoint {
        let cleaned = rawCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0 != "-" && !$0.isWhitespace }

        guard !cleaned.isEmpty else {
            throw QuickConnectError.emptyInput
        }
        guard cleaned.count == 6 else {
            throw QuickConnectError.invalidCodeLength
        }

        var val30: UInt32 = 0
        for ch in cleaned {
            let digit = try decodeChar(ch)
            val30 = (val30 << 5) | digit
        }

        let payload26 = val30 >> 4
        let receivedCrc = val30 & 0xF
        guard receivedCrc == checksum4(for: payload26) else {
            throw QuickConnectError.checksumMismatch
        }

        let subnetType = (payload26 >> 24) & 0x3
        let ipPayload24 = payload26 & 0x00FF_FFFF

        switch subnetType {
        case 0:
            let portOffset = (ipPayload24 >> 16) & 0xFF
            let a = (ipPayload24 >> 8) & 0xFF
            let b = ipPayload24 & 0xFF
            let port = QuickScreenDefaults.controlPort + UInt16(portOffset)
            return ResolvedEndpoint(host: "192.168.\(a).\(b)", port: port, source: .quickCode)
        case 1:
            let a = (ipPayload24 >> 16) & 0xFF
            let b = (ipPayload24 >> 8) & 0xFF
            let c = ipPayload24 & 0xFF
            return ResolvedEndpoint(host: "10.\(a).\(b).\(c)", port: QuickScreenDefaults.controlPort, source: .quickCode)
        case 2:
            let x = (ipPayload24 >> 16) & 0xFF
            guard x <= 15 else {
                throw QuickConnectError.unsupportedSubnet
            }
            let a = (ipPayload24 >> 8) & 0xFF
            let b = ipPayload24 & 0xFF
            return ResolvedEndpoint(host: "172.\(16 + x).\(a).\(b)", port: QuickScreenDefaults.controlPort, source: .quickCode)
        default:
            throw QuickConnectError.unsupportedSubnet
        }
    }

    public static func resolve(_ rawInput: String) throws -> ResolvedEndpoint {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QuickConnectError.emptyInput
        }

        if trimmed.contains(".") || trimmed.contains(":") {
            let components = trimmed.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if components.count == 1 {
                guard parseIPv4Octets(trimmed) != nil else {
                    throw QuickConnectError.invalidAddress
                }
                return ResolvedEndpoint(host: trimmed, port: QuickScreenDefaults.controlPort, source: .directAddress)
            } else if components.count == 2 {
                let hostStr = String(components[0])
                let portStr = String(components[1])
                guard parseIPv4Octets(hostStr) != nil,
                      let portVal = UInt16(portStr),
                      portVal > 0 else {
                    throw QuickConnectError.invalidAddress
                }
                return ResolvedEndpoint(host: hostStr, port: portVal, source: .directAddress)
            } else {
                throw QuickConnectError.invalidAddress
            }
        }

        return try decodeCode(trimmed)
    }
}
