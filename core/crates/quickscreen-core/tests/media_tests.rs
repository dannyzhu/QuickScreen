use quickscreen_core::media::{
    make_nack_packet, make_probe_packet, parse_nack_packet, FrameAssembler, MediaFlags,
    MediaHeader, MediaPacketizer, PacketType, MAX_MEDIA_PAYLOAD_BYTES, MEDIA_HEADER_LEN,
    MEDIA_MAGIC_VER, RETRANSMIT_BUFFER_CAPACITY,
};

#[test]
fn encodes_and_decodes_exact_16_byte_big_endian_header() {
    let hdr = MediaHeader {
        pkt_type: PacketType::Video,
        flags: MediaFlags::IS_KEYFRAME | MediaFlags::END_OF_FRAME | MediaFlags::CODEC_CONFIG,
        seq_num: 0x0123,
        frame_id: 0x0405_0607,
        pts_ms: 0x0809_0A0B,
        frag_idx: 2,
        frag_total: 3,
    };

    let bytes = hdr.to_bytes();
    assert_eq!(bytes.len(), MEDIA_HEADER_LEN);
    assert_eq!(
        bytes,
        [
            MEDIA_MAGIC_VER,
            0x01,
            0x07,
            0x00,
            0x01,
            0x23,
            0x04,
            0x05,
            0x06,
            0x07,
            0x08,
            0x09,
            0x0A,
            0x0B,
            0x02,
            0x03,
        ]
    );

    let parsed = MediaHeader::from_bytes(&bytes).expect("valid 16B header");
    assert_eq!(parsed, hdr);
}

#[test]
fn fragments_video_frame_into_1200_byte_max_payloads_with_flags() {
    let mut packetizer = MediaPacketizer::new();
    let frame_data: Vec<u8> = (0..3000).map(|i| (i % 251) as u8).collect();
    let packets = packetizer
        .packetize_video(42, 1234, true, false, &frame_data)
        .expect("3000B video frame should fragment into 3 packets");

    assert_eq!(packets.len(), 3);
    assert_eq!(packets[0].len(), MEDIA_HEADER_LEN + MAX_MEDIA_PAYLOAD_BYTES);
    assert_eq!(packets[1].len(), MEDIA_HEADER_LEN + MAX_MEDIA_PAYLOAD_BYTES);
    assert_eq!(packets[2].len(), MEDIA_HEADER_LEN + 600);

    let h0 = MediaHeader::from_bytes(&packets[0][..MEDIA_HEADER_LEN]).unwrap();
    let h1 = MediaHeader::from_bytes(&packets[1][..MEDIA_HEADER_LEN]).unwrap();
    let h2 = MediaHeader::from_bytes(&packets[2][..MEDIA_HEADER_LEN]).unwrap();

    assert_eq!(h0.seq_num, 0);
    assert_eq!(h1.seq_num, 1);
    assert_eq!(h2.seq_num, 2);
    assert_eq!(h0.frag_idx, 0);
    assert_eq!(h0.frag_total, 3);
    assert_eq!(h0.flags, MediaFlags::IS_KEYFRAME);
    assert_eq!(h1.flags, MediaFlags::IS_KEYFRAME);
    assert_eq!(h2.flags, MediaFlags::IS_KEYFRAME | MediaFlags::END_OF_FRAME);
}

#[test]
fn builds_and_parses_nack_and_probe_packets() {
    let nack = make_nack_packet(&[10, 11, 65535]).expect("nack packet");
    let hdr = MediaHeader::from_bytes(&nack[..MEDIA_HEADER_LEN]).unwrap();
    assert_eq!(hdr.pkt_type, PacketType::Nack);
    let seqs = parse_nack_packet(&nack).expect("parse nack");
    assert_eq!(seqs, vec![10, 11, 65535]);

    let probe = make_probe_packet(7, 999);
    let phdr = MediaHeader::from_bytes(&probe[..MEDIA_HEADER_LEN]).unwrap();
    assert_eq!(phdr.pkt_type, PacketType::Probe);
    assert_eq!(phdr.seq_num, 7);
    assert_eq!(phdr.pts_ms, 999);
}

#[test]
fn retains_2048_packets_for_nack_retransmit_and_flags_force_idr_on_eviction() {
    let mut packetizer = MediaPacketizer::new();
    let mut sent = Vec::new();
    let total = RETRANSMIT_BUFFER_CAPACITY + 4;
    for frame_id in 0..total as u32 {
        let pkts = packetizer
            .packetize_video(
                frame_id,
                frame_id * 16,
                frame_id == 0,
                false,
                &[frame_id as u8; 100],
            )
            .unwrap();
        sent.extend(pkts);
    }

    // Sequence numbers 0..=3 were evicted (total - RETRANSMIT_BUFFER_CAPACITY = 4),
    // while 4..=(total - 1) are still cached.
    let last_seq = (total - 1) as u16;
    assert!(packetizer.get_retransmit(0).is_none());
    assert!(packetizer.get_retransmit(3).is_none());
    assert_eq!(packetizer.get_retransmit(4).unwrap(), sent[4].as_slice());
    assert_eq!(
        packetizer.get_retransmit(last_seq).unwrap(),
        sent[last_seq as usize].as_slice()
    );

    let ok_resp = packetizer.handle_nack(&[4, 100, last_seq]);
    assert!(!ok_resp.force_idr);
    assert_eq!(ok_resp.packets.len(), 3);
    assert_eq!(ok_resp.packets[1], sent[100]);

    let evicted_resp = packetizer.handle_nack(&[2, 200]);
    assert!(evicted_resp.force_idr);
    assert_eq!(evicted_resp.packets.len(), 1);
    assert_eq!(evicted_resp.packets[0], sent[200]);
}

#[test]
fn reassembles_out_of_order_fragments_and_emits_nack_for_missing_seq() {
    let mut packetizer = MediaPacketizer::new();
    let mut assembler = FrameAssembler::new();

    let payload: Vec<u8> = (0..3100).map(|i| ((i * 7) % 256) as u8).collect();
    let packets = packetizer
        .packetize_video(10, 500, true, true, &payload)
        .unwrap();
    assert_eq!(packets.len(), 3);

    // Deliver fragment 0 (seq 0)
    let out0 = assembler.push_packet(&packets[0]).unwrap();
    assert!(out0.frame.is_none());
    assert!(out0.nack_seqs.is_empty());
    assert!(!out0.request_force_idr);

    // Deliver fragment 2 (seq 2), skipping seq 1 -> should emit NACK for [1]
    let out2 = assembler.push_packet(&packets[2]).unwrap();
    assert!(out2.frame.is_none());
    assert_eq!(out2.nack_seqs, vec![1]);
    assert!(!out2.request_force_idr);

    // Retransmit seq 1 from packetizer ring buffer and deliver to assembler -> completes frame!
    let retransmit = packetizer.handle_nack(&out2.nack_seqs);
    assert!(!retransmit.force_idr);
    assert_eq!(retransmit.packets.len(), 1);

    let out1 = assembler.push_packet(&retransmit.packets[0]).unwrap();
    let frame = out1.frame.expect("frame should complete upon retransmit");
    assert_eq!(frame.frame_id, 10);
    assert_eq!(frame.pts_ms, 500);
    assert_eq!(frame.pkt_type, PacketType::Video);
    assert!(frame.is_keyframe);
    assert!(frame.is_codec_config);
    assert_eq!(frame.data, payload);
}

#[test]
fn requests_force_idr_on_unrecoverable_sequence_gap() {
    let mut packetizer = MediaPacketizer::new();
    let mut assembler = FrameAssembler::new();

    // Frame 0 arrives fine (seq 0)
    let f0 = packetizer
        .packetize_video(0, 0, true, false, &[0xAA; 200])
        .unwrap();
    let out0 = assembler.push_packet(&f0[0]).unwrap();
    assert!(out0.frame.is_some());

    // Simulate massive drop exceeding sender retransmit window
    let drop_count = (RETRANSMIT_BUFFER_CAPACITY + 44) as u32;
    let mut last_pkts = Vec::new();
    for frame_id in 1..=drop_count {
        last_pkts = packetizer
            .packetize_video(frame_id, frame_id * 16, false, false, &[0xBB; 200])
            .unwrap();
    }

    let out_after_gap = assembler.push_packet(&last_pkts[0]).unwrap();
    assert!(out_after_gap.request_force_idr);
}

#[test]
fn retains_full_500_fragment_4k_keyframe_for_nack_without_eviction() {
    let mut packetizer = MediaPacketizer::new();
    let payload: Vec<u8> = (0..600_000).map(|i| ((i * 29 + 7) % 251) as u8).collect();
    let packets = packetizer
        .packetize_video(1, 33, true, false, &payload)
        .expect("600,000B 4K keyframe should packetize");
    assert_eq!(packets.len(), 500);

    assert_eq!(packetizer.get_retransmit(0).unwrap(), packets[0].as_slice());
    assert_eq!(
        packetizer.get_retransmit(10).unwrap(),
        packets[10].as_slice()
    );
    assert_eq!(
        packetizer.get_retransmit(499).unwrap(),
        packets[499].as_slice()
    );

    let resp = packetizer.handle_nack(&[0, 10, 499]);
    assert!(!resp.force_idr);
    assert_eq!(resp.packets.len(), 3);
    assert_eq!(resp.packets[0], packets[0]);
    assert_eq!(resp.packets[1], packets[10]);
    assert_eq!(resp.packets[2], packets[499]);
}

#[test]
fn handles_306000_and_306001_byte_4k_keyframes_with_12bit_fragment_extension() {
    let mut packetizer = MediaPacketizer::new();
    let mut assembler = FrameAssembler::new();

    // Exact legacy 255-fragment boundary: 255 * 1200 = 306,000 bytes.
    // Byte 3 must remain 0x00 for backward compatibility.
    let frame_306000: Vec<u8> = (0..306_000).map(|i| ((i * 31) % 251) as u8).collect();
    let pkts_306000 = packetizer
        .packetize_video(100, 1000, true, false, &frame_306000)
        .expect("306,000B frame must packetize");
    assert_eq!(pkts_306000.len(), 255);
    for pkt in &pkts_306000 {
        assert_eq!(pkt[3], 0x00, "Byte 3 must remain 0x00 for <= 255 fragments");
    }

    let mut assembled_306000 = None;
    for pkt in &pkts_306000 {
        let out = assembler.push_packet(pkt).unwrap();
        if let Some(f) = out.frame {
            assembled_306000 = Some(f);
        }
    }
    let f1 = assembled_306000.expect("306,000B frame should reassemble");
    assert_eq!(f1.frame_id, 100);
    assert!(f1.is_keyframe);
    assert_eq!(f1.data, frame_306000);

    // 306,001 bytes -> 256 fragments (exceeds 8-bit frag_total, exercises 12-bit Byte 3 extension).
    let frame_306001: Vec<u8> = (0..306_001).map(|i| ((i * 17 + 5) % 253) as u8).collect();
    let pkts_306001 = packetizer
        .packetize_video(101, 1016, true, false, &frame_306001)
        .expect("306,001B frame must packetize with 12-bit extension");
    assert_eq!(pkts_306001.len(), 256);
    assert_eq!(
        pkts_306001[0][3], 0x01,
        "frag_idx=0 (hi=0), frag_total=256 (hi=1) => Byte 3 == 0x01"
    );

    let mut assembled_306001 = None;
    for pkt in &pkts_306001 {
        let out = assembler.push_packet(pkt).unwrap();
        if let Some(f) = out.frame {
            assembled_306001 = Some(f);
        }
    }
    let f2 = assembled_306001.expect("306,001B frame should reassemble");
    assert_eq!(f2.frame_id, 101);
    assert!(f2.is_keyframe);
    assert_eq!(f2.data, frame_306001);

    // Also test frag_idx >= 256 (e.g., 400,000 bytes -> 334 fragments)
    let frame_400k: Vec<u8> = (0..400_000).map(|i| ((i * 11 + 3) % 249) as u8).collect();
    let pkts_400k = packetizer
        .packetize_video(102, 1033, true, false, &frame_400k)
        .expect("400,000B 4K keyframe must packetize");
    assert_eq!(pkts_400k.len(), 334);
    assert_eq!(
        pkts_400k[256][3], 0x11,
        "frag_idx=256 (hi=1), frag_total=334 (hi=1) => Byte 3 == 0x11"
    );

    let mut assembled_400k = None;
    for pkt in &pkts_400k {
        let out = assembler.push_packet(pkt).unwrap();
        if let Some(f) = out.frame {
            assembled_400k = Some(f);
        }
    }
    let f3 = assembled_400k.expect("400,000B frame should reassemble");
    assert_eq!(f3.data, frame_400k);

    // Exceeding 4095 * 1200 = 4,914,000 bytes must return FrameTooLarge
    let too_large = vec![0u8; 4095 * MAX_MEDIA_PAYLOAD_BYTES + 1];
    assert!(packetizer
        .packetize_video(103, 1050, true, false, &too_large)
        .is_err());
}

#[test]
fn authenticates_and_rejects_udp_probe_packets_with_hmac_tag() {
    use quickscreen_core::media::{
        make_authenticated_probe_packet, verify_authenticated_probe_packet, UDP_PROBE_AUTH_TAG_LEN,
    };

    let pkt = make_authenticated_probe_packet(42, 1000, "sess-abc123", "tok_secret_value");
    assert_eq!(pkt.len(), MEDIA_HEADER_LEN + UDP_PROBE_AUTH_TAG_LEN);
    assert!(verify_authenticated_probe_packet(
        &pkt,
        "sess-abc123",
        "tok_secret_value"
    ));
    // Wrong token, wrong session_id, tampered byte, or unauthenticated 16B probe must fail
    assert!(!verify_authenticated_probe_packet(
        &pkt,
        "sess-abc123",
        "tok_wrong_value"
    ));
    assert!(!verify_authenticated_probe_packet(
        &pkt,
        "sess-other",
        "tok_secret_value"
    ));
    let mut tampered = pkt.clone();
    tampered[MEDIA_HEADER_LEN] ^= 0xFF;
    assert!(!verify_authenticated_probe_packet(
        &tampered,
        "sess-abc123",
        "tok_secret_value"
    ));
    let unauth = make_probe_packet(42, 1000);
    assert!(!verify_authenticated_probe_packet(
        &unauth,
        "sess-abc123",
        "tok_secret_value"
    ));
}

#[test]
fn encoder_flags_survive_fragmentation_and_leave_payload_and_legacy_frames_intact() {
    use quickscreen_core::media::EncoderKind::*;
    let payload = vec![7; 2100];
    let mut tx = MediaPacketizer::new();
    let mut rx = FrameAssembler::new();
    for (id, kind, flag) in [(1, Hardware, 8), (2, Software, 16), (3, Unknown, 0)] {
        let packets = tx
            .packetize_video_with_encoder(id, 0, true, false, kind, &payload)
            .unwrap();
        assert_eq!(packets[0][2], flag | 1);
        assert_eq!(packets[1][2], flag | 3);
        assert!(rx.push_packet(&packets[1]).unwrap().frame.is_none());
        let frame = rx.push_packet(&packets[0]).unwrap().frame.unwrap();
        assert_eq!(frame.encoder, kind);
        assert_eq!(frame.data, payload);
    }
    let mut mixed = tx.packetize_video(4, 0, true, false, &payload).unwrap();
    mixed[0][2] |= 8;
    mixed[1][2] |= 16;
    rx.push_packet(&mixed[0]).unwrap();
    assert_eq!(
        rx.push_packet(&mixed[1]).unwrap().frame.unwrap().encoder,
        Unknown
    );
}
