import XCTest
@testable import CoreBridge
@testable import QuickScreenKit

final class WireProtocolTests: XCTestCase {
    func testTcpFrameRoundTripAndIncrementalStreamingDecode() throws {
        let payload1 = Data(#"{"type":"HELLO","protocol_version":1}"#.utf8)
        let payload2 = Data([0xA1, 0x01, 0x03, 0x00, 0x00, 0x01])

        let frame1 = WireFrameCodec.encode(channel: .control, payload: payload1)
        XCTAssertEqual(frame1[0], 0x24)
        XCTAssertEqual(frame1[1], 0x00)
        // Length 37 = 0x00000025 Big Endian
        XCTAssertEqual(Array(frame1[2..<6]), [0x00, 0x00, 0x00, UInt8(payload1.count)])

        let frame2 = WireFrameCodec.encode(channel: .mediaFallback, payload: payload2)
        XCTAssertEqual(frame2[0], 0x24)
        XCTAssertEqual(frame2[1], 0x01)

        // Feed split across arbitrary chunk boundaries
        var combined = Data()
        combined.append(frame1)
        combined.append(frame2)

        var decoder = WireFrameStreamDecoder()
        let firstPart = try decoder.feed(combined.prefix(10))
        XCTAssertTrue(firstPart.isEmpty)

        let rest = try decoder.feed(combined.dropFirst(10))
        XCTAssertEqual(rest.count, 2)
        XCTAssertEqual(rest[0], WireFrame(channel: .control, payload: payload1))
        XCTAssertEqual(rest[1], WireFrame(channel: .mediaFallback, payload: payload2))
    }

    func testTcpFrameDecoderRejectsInvalidMagicByte() {
        var decoder = WireFrameStreamDecoder()
        XCTAssertThrowsError(try decoder.feed(Data([0xFF, 0x00, 0x00, 0x00, 0x00, 0x01, 0x41]))) { error in
            XCTAssertEqual(error as? WireProtocolError, .invalidMagic(0xFF))
        }
    }

    func testSenderEncoderFlagsOnEveryFragment() {
        for (kind, flag) in [(VideoEncoderKind.hardware, UInt8(8)), (.software, 16), (.unknown, 0)] {
            let frame = EncodedVideoFrame(
                frameID: 1, ptsMs: 5, isKeyFrame: false, encoder: kind, codec: .h264,
                annexBData: Data(repeating: 5, count: 1800)
            )
            var seq: UInt16 = 0
            let packets = MediaPacketCodec.packetizeVideoFrame(frame, nextSeqNum: &seq, maxPayloadBytes: 1200)
            XCTAssertEqual(packets.map { $0[2] }, [flag, flag | MediaPacketFlags.endOfFrame])
        }
    }

    func testMediaPacketHeader16BytesBigEndianLayoutAndFragmentation() throws {
        // 2600 bytes splits into 3 fragments with 1200B max payload: 1200, 1200, 200
        let framePayload = Data((0..<2600).map { UInt8($0 & 0xFF) })
        let frame = EncodedVideoFrame(
            frameID: 0x01020304,
            ptsMs: 0x05060708,
            isKeyFrame: true,
            isCodecConfig: true,
            codec: .h265,
            annexBData: framePayload
        )

        var seqNum: UInt16 = 0x1122
        let packets = MediaPacketCodec.packetizeVideoFrame(frame, nextSeqNum: &seqNum, maxPayloadBytes: 1200)
        XCTAssertEqual(packets.count, 3)
        XCTAssertEqual(seqNum, 0x1125)

        // Verify exact 16-byte Big-Endian header bytes on packet 0
        let p0 = packets[0]
        XCTAssertEqual(p0.count, 16 + 1200)
        XCTAssertEqual(p0[0], 0xA1) // magic_ver
        XCTAssertEqual(p0[1], 0x01) // Video
        XCTAssertEqual(p0[2], 0x05) // IS_KEYFRAME (0x01) | CODEC_CONFIG (0x04), NOT END_OF_FRAME
        XCTAssertEqual(p0[3], 0x00) // reserved
        XCTAssertEqual(Array(p0[4..<6]), [0x11, 0x22]) // seq_num BE
        XCTAssertEqual(Array(p0[6..<10]), [0x01, 0x02, 0x03, 0x04]) // frame_id BE
        XCTAssertEqual(Array(p0[10..<14]), [0x05, 0x06, 0x07, 0x08]) // pts_ms BE
        XCTAssertEqual(p0[14], 0) // frag_idx
        XCTAssertEqual(p0[15], 3) // frag_total

        // Verify END_OF_FRAME flag on last fragment (packet 2)
        let decodedLast = try MediaPacketCodec.decodePacket(packets[2])
        XCTAssertEqual(decodedLast.header.flags & MediaPacketFlags.endOfFrame, MediaPacketFlags.endOfFrame)
        XCTAssertEqual(decodedLast.header.fragIndex, 2)
        XCTAssertEqual(decodedLast.header.fragTotal, 3)
        XCTAssertEqual(decodedLast.payload.count, 200)

        // Reassemble all payloads and confirm bit-exact match
        var reassembled = Data()
        for raw in packets {
            let decoded = try MediaPacketCodec.decodePacket(raw)
            reassembled.append(decoded.payload)
        }
        XCTAssertEqual(reassembled, framePayload)
    }

    func testPinHmacSha256MatchesRFCKnownVector() {
        // Independent RFC 2104 HMAC-SHA256(key="nonce-test-123", msg="4829")
        let expected = "9c63fb3bf70e89a0e47f70b25bbb907a3db6476ce5e787b1ae7fd50f4de49673"
        let mac = PinAuth.computeHmacHex(nonce: "nonce-test-123", pin: "4829")
        XCTAssertEqual(mac, expected)
        XCTAssertTrue(PinAuth.verifyHmacHex(nonce: "nonce-test-123", pin: "4829", expectedHex: expected))
        XCTAssertFalse(PinAuth.verifyHmacHex(nonce: "nonce-test-123", pin: "0000", expectedHex: expected))
    }
}
