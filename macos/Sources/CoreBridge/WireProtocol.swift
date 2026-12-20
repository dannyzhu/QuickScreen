import CryptoKit
import Foundation
import QuickScreenKit

public enum WireChannel: UInt8, Sendable, Equatable {
    case control = 0
    case mediaFallback = 1
}

public struct WireFrame: Sendable, Equatable {
    public let channel: WireChannel
    public let payload: Data

    public init(channel: WireChannel, payload: Data) {
        self.channel = channel
        self.payload = payload
    }
}

public enum WireProtocolError: Error, Sendable, Equatable {
    case invalidMagic(UInt8)
    case invalidChannel(UInt8)
    case payloadTooLarge(UInt32)
    case packetTooShort(Int)
    case invalidMediaMagic(UInt8)
    case invalidPacketType(UInt8)
}

/// Unified TCP framing matching `quickscreen-core`:
/// `[0x24][channel:u8 (0=JSON Control, 1=Media Fallback)][len:u32 BE][payload]`
public enum WireFrameCodec {
    public static let magicByte: UInt8 = 0x24
    public static let headerSize: Int = 6
    public static let maxPayloadLength: UInt32 = 16 * 1024 * 1024

    public static func encode(channel: WireChannel, payload: Data) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        out.append(magicByte)
        out.append(channel.rawValue)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

public struct WireFrameStreamDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func feed(_ chunk: Data) throws -> [WireFrame] {
        buffer.append(chunk)
        var frames: [WireFrame] = []

        while buffer.count >= WireFrameCodec.headerSize {
            let start = buffer.startIndex
            let magic = buffer[start]
            guard magic == WireFrameCodec.magicByte else {
                buffer.removeAll()
                throw WireProtocolError.invalidMagic(magic)
            }

            let channelByte = buffer[start + 1]
            guard let channel = WireChannel(rawValue: channelByte) else {
                buffer.removeAll()
                throw WireProtocolError.invalidChannel(channelByte)
            }

            let len = (UInt32(buffer[start + 2]) << 24)
                | (UInt32(buffer[start + 3]) << 16)
                | (UInt32(buffer[start + 4]) << 8)
                | UInt32(buffer[start + 5])

            guard len <= WireFrameCodec.maxPayloadLength else {
                buffer.removeAll()
                throw WireProtocolError.payloadTooLarge(len)
            }

            let totalSize = WireFrameCodec.headerSize + Int(len)
            guard buffer.count >= totalSize else {
                break
            }

            let payloadStart = start + WireFrameCodec.headerSize
            let payloadEnd = start + totalSize
            let payload = Data(buffer[payloadStart..<payloadEnd])
            buffer.removeSubrange(start..<payloadEnd)
            frames.append(WireFrame(channel: channel, payload: payload))
        }

        return frames
    }
}

public enum MediaPacketType: UInt8, Sendable, Equatable {
    case video = 0x01
    case audio = 0x02
    case nack = 0x03
    case probe = 0x04
}

public enum MediaPacketFlags {
    public static let isKeyFrame: UInt8 = 0x01
    public static let endOfFrame: UInt8 = 0x02
    public static let codecConfig: UInt8 = 0x04
    public static let hardwareEncoder: UInt8 = 0x08
    public static let softwareEncoder: UInt8 = 0x10
}

public struct MediaPacketHeader: Sendable, Equatable {
    public static let magicVersion: UInt8 = 0xA1
    public static let byteSize: Int = 16

    public let packetType: MediaPacketType
    public let flags: UInt8
    public let seqNum: UInt16
    public let frameID: UInt32
    public let ptsMs: UInt32
    public let fragIndex: UInt8
    public let fragTotal: UInt8

    public init(
        packetType: MediaPacketType,
        flags: UInt8,
        seqNum: UInt16,
        frameID: UInt32,
        ptsMs: UInt32,
        fragIndex: UInt8,
        fragTotal: UInt8
    ) {
        self.packetType = packetType
        self.flags = flags
        self.seqNum = seqNum
        self.frameID = frameID
        self.ptsMs = ptsMs
        self.fragIndex = fragIndex
        self.fragTotal = fragTotal
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.byteSize)
        out.append(Self.magicVersion)
        out.append(packetType.rawValue)
        out.append(flags)
        out.append(0x00) // reserved
        var seqBE = seqNum.bigEndian
        var frameBE = frameID.bigEndian
        var ptsBE = ptsMs.bigEndian
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &frameBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &ptsBE) { out.append(contentsOf: $0) }
        out.append(fragIndex)
        out.append(fragTotal)
        return out
    }
}

public struct DecodedMediaPacket: Sendable, Equatable {
    public let header: MediaPacketHeader
    public let payload: Data

    public init(header: MediaPacketHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }
}

public enum MediaPacketCodec {
    public static let defaultMaxPayloadBytes = 1200

    public static func packetizeVideoFrame(
        _ frame: EncodedVideoFrame,
        nextSeqNum: inout UInt16,
        maxPayloadBytes: Int = defaultMaxPayloadBytes
    ) -> [Data] {
        let data = frame.annexBData
        let mtu = max(1, maxPayloadBytes)
        let totalFrags = max(1, (data.count + mtu - 1) / mtu)
        let fragCount = min(totalFrags, Int(UInt8.max))
        let effectiveChunkSize = (totalFrags > Int(UInt8.max))
            ? ((data.count + fragCount - 1) / fragCount)
            : mtu

        var packets: [Data] = []
        packets.reserveCapacity(fragCount)

        for idx in 0..<fragCount {
            let start = idx * effectiveChunkSize
            let end = min(data.count, start + effectiveChunkSize)
            let chunk = start < end ? data.subdata(in: start..<end) : Data()

            var flags: UInt8 = 0
            if frame.isKeyFrame { flags |= MediaPacketFlags.isKeyFrame }
            if frame.isCodecConfig { flags |= MediaPacketFlags.codecConfig }
            switch frame.encoder {
            case .hardware: flags |= MediaPacketFlags.hardwareEncoder
            case .software: flags |= MediaPacketFlags.softwareEncoder
            case .unknown: break
            }
            if idx == fragCount - 1 { flags |= MediaPacketFlags.endOfFrame }

            let header = MediaPacketHeader(
                packetType: .video,
                flags: flags,
                seqNum: nextSeqNum,
                frameID: frame.frameID,
                ptsMs: frame.ptsMs,
                fragIndex: UInt8(idx),
                fragTotal: UInt8(fragCount)
            )
            nextSeqNum &+= 1

            var packet = header.encode()
            packet.append(chunk)
            packets.append(packet)
        }
        return packets
    }

    public static func packetizeAudio(_ packet: EncodedAudioPacket, nextSeqNum: inout UInt16) -> Data {
        let header = MediaPacketHeader(
            packetType: .audio,
            flags: MediaPacketFlags.endOfFrame,
            seqNum: nextSeqNum,
            frameID: UInt32(nextSeqNum),
            ptsMs: packet.ptsMs,
            fragIndex: 0,
            fragTotal: 1
        )
        nextSeqNum &+= 1
        var out = header.encode()
        out.append(packet.payload)
        return out
    }

    public static func makeProbePacket(seqNum: UInt16, sessionID: String) -> Data {
        let header = MediaPacketHeader(
            packetType: .probe,
            flags: MediaPacketFlags.endOfFrame,
            seqNum: seqNum,
            frameID: 0,
            ptsMs: 0,
            fragIndex: 0,
            fragTotal: 1
        )
        var out = header.encode()
        out.append(Data(sessionID.utf8))
        return out
    }

    public static func decodePacket(_ data: Data) throws -> DecodedMediaPacket {
        guard data.count >= MediaPacketHeader.byteSize else {
            throw WireProtocolError.packetTooShort(data.count)
        }
        let s = data.startIndex
        let magic = data[s]
        guard magic == MediaPacketHeader.magicVersion else {
            throw WireProtocolError.invalidMediaMagic(magic)
        }
        guard let pktType = MediaPacketType(rawValue: data[s + 1]) else {
            throw WireProtocolError.invalidPacketType(data[s + 1])
        }
        let flags = data[s + 2]
        let seqNum = (UInt16(data[s + 4]) << 8) | UInt16(data[s + 5])
        let frameID = (UInt32(data[s + 6]) << 24)
            | (UInt32(data[s + 7]) << 16)
            | (UInt32(data[s + 8]) << 8)
            | UInt32(data[s + 9])
        let ptsMs = (UInt32(data[s + 10]) << 24)
            | (UInt32(data[s + 11]) << 16)
            | (UInt32(data[s + 12]) << 8)
            | UInt32(data[s + 13])
        let fragIdx = data[s + 14]
        let fragTotal = data[s + 15]

        let header = MediaPacketHeader(
            packetType: pktType,
            flags: flags,
            seqNum: seqNum,
            frameID: frameID,
            ptsMs: ptsMs,
            fragIndex: fragIdx,
            fragTotal: fragTotal
        )
        let payload = Data(data[(s + MediaPacketHeader.byteSize)...])
        return DecodedMediaPacket(header: header, payload: payload)
    }
}

public enum PinAuth {
    public static func computeHmacHex(nonce: String, pin: String) -> String {
        let key = SymmetricKey(data: Data(nonce.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(pin.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyHmacHex(nonce: String, pin: String, expectedHex: String) -> Bool {
        let computed = computeHmacHex(nonce: nonce, pin: pin)
        let a = Array(computed.lowercased().utf8)
        let b = Array(expectedHex.lowercased().utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}
