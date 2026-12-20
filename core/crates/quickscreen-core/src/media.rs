use std::collections::{BTreeMap, HashSet};
use subtle::ConstantTimeEq;
use thiserror::Error;

use crate::auth::hmac_sha256_bytes;

pub const MEDIA_MAGIC_VER: u8 = 0xA1;
pub const MEDIA_HEADER_LEN: usize = 16;
pub const MAX_MEDIA_PAYLOAD_BYTES: usize = 1200;
pub const MAX_MEDIA_FRAGS: usize = 4095;
pub const MAX_MEDIA_FRAME_BYTES: usize = MAX_MEDIA_FRAGS * MAX_MEDIA_PAYLOAD_BYTES;
pub const RETRANSMIT_BUFFER_CAPACITY: usize = 2048;
pub const MAX_NACK_SEQS: usize = 16;
pub const UDP_PROBE_AUTH_TAG_LEN: usize = 8;

pub struct MediaFlags;

impl MediaFlags {
    pub const NONE: u8 = 0x00;
    pub const IS_KEYFRAME: u8 = 0x01;
    pub const END_OF_FRAME: u8 = 0x02;
    pub const CODEC_CONFIG: u8 = 0x04;
    pub const HARDWARE_ENCODER: u8 = 0x08;
    pub const SOFTWARE_ENCODER: u8 = 0x10;
}

/// Reported by the sender, independent of codec and receiver decoder.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EncoderKind {
    #[default]
    Unknown,
    Hardware,
    Software,
}

impl EncoderKind {
    fn flag(self) -> u8 {
        match self {
            Self::Hardware => MediaFlags::HARDWARE_ENCODER,
            Self::Software => MediaFlags::SOFTWARE_ENCODER,
            Self::Unknown => 0,
        }
    }

    fn from_flags(flags: u8) -> Self {
        match flags & (MediaFlags::HARDWARE_ENCODER | MediaFlags::SOFTWARE_ENCODER) {
            MediaFlags::HARDWARE_ENCODER => Self::Hardware,
            MediaFlags::SOFTWARE_ENCODER => Self::Software,
            _ => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum PacketType {
    Video = 0x01,
    Audio = 0x02,
    Nack = 0x03,
    Probe = 0x04,
}

impl PacketType {
    pub fn from_u8(val: u8) -> Result<Self, MediaError> {
        match val {
            0x01 => Ok(Self::Video),
            0x02 => Ok(Self::Audio),
            0x03 => Ok(Self::Nack),
            0x04 => Ok(Self::Probe),
            other => Err(MediaError::UnknownPacketType(other)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum MediaError {
    #[error("packet too short: {0} bytes (minimum 16)")]
    PacketTooShort(usize),
    #[error("invalid magic/version byte: 0x{0:02x} (expected 0xA1)")]
    InvalidMagic(u8),
    #[error("unknown packet type: 0x{0:02x}")]
    UnknownPacketType(u8),
    #[error("frame payload too large: {0} bytes exceeds max 4095 * 1200")]
    FrameTooLarge(usize),
    #[error("empty frame payload")]
    EmptyPayload,
    #[error("invalid fragment metadata: idx={frag_idx}, total={frag_total}")]
    InvalidFragmentMeta { frag_idx: u16, frag_total: u16 },
    #[error("invalid NACK payload length: {0}")]
    InvalidNackPayload(usize),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MediaHeader {
    pub pkt_type: PacketType,
    pub flags: u8,
    pub seq_num: u16,
    pub frame_id: u32,
    pub pts_ms: u32,
    pub frag_idx: u16,
    pub frag_total: u16,
}

impl MediaHeader {
    pub fn to_bytes(&self) -> [u8; MEDIA_HEADER_LEN] {
        let mut out = [0u8; MEDIA_HEADER_LEN];
        out[0] = MEDIA_MAGIC_VER;
        out[1] = self.pkt_type as u8;
        out[2] = self.flags;
        // Byte 3 (frag_hi): upper 4 bits = high nibble of 12-bit frag_idx,
        // lower 4 bits = high nibble of 12-bit frag_total.
        // Remains 0x00 whenever frag_idx <= 255 and frag_total <= 255.
        out[3] = ((((self.frag_idx >> 8) & 0x0F) << 4) | ((self.frag_total >> 8) & 0x0F)) as u8;
        out[4..6].copy_from_slice(&self.seq_num.to_be_bytes());
        out[6..10].copy_from_slice(&self.frame_id.to_be_bytes());
        out[10..14].copy_from_slice(&self.pts_ms.to_be_bytes());
        out[14] = (self.frag_idx & 0xFF) as u8;
        out[15] = (self.frag_total & 0xFF) as u8;
        out
    }

    pub fn from_bytes(buf: &[u8]) -> Result<Self, MediaError> {
        if buf.len() < MEDIA_HEADER_LEN {
            return Err(MediaError::PacketTooShort(buf.len()));
        }
        if buf[0] != MEDIA_MAGIC_VER {
            return Err(MediaError::InvalidMagic(buf[0]));
        }
        let pkt_type = PacketType::from_u8(buf[1])?;
        let flags = buf[2];
        let frag_hi = buf[3];
        let seq_num = u16::from_be_bytes([buf[4], buf[5]]);
        let frame_id = u32::from_be_bytes([buf[6], buf[7], buf[8], buf[9]]);
        let pts_ms = u32::from_be_bytes([buf[10], buf[11], buf[12], buf[13]]);
        let frag_idx = (u16::from(frag_hi >> 4) << 8) | u16::from(buf[14]);
        let frag_total = (u16::from(frag_hi & 0x0F) << 8) | u16::from(buf[15]);
        Ok(Self {
            pkt_type,
            flags,
            seq_num,
            frame_id,
            pts_ms,
            frag_idx,
            frag_total,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NackResponse {
    pub packets: Vec<Vec<u8>>,
    pub force_idr: bool,
}

pub struct MediaPacketizer {
    next_seq: u16,
    retransmit_ring: Vec<Option<(u16, Vec<u8>)>>,
}

impl Default for MediaPacketizer {
    fn default() -> Self {
        Self::new()
    }
}

impl MediaPacketizer {
    pub fn new() -> Self {
        Self {
            next_seq: 0,
            retransmit_ring: vec![None; RETRANSMIT_BUFFER_CAPACITY],
        }
    }

    pub fn get_retransmit(&self, seq_num: u16) -> Option<&[u8]> {
        let slot = (seq_num as usize) % RETRANSMIT_BUFFER_CAPACITY;
        match &self.retransmit_ring[slot] {
            Some((stored_seq, pkt)) if *stored_seq == seq_num => Some(pkt.as_slice()),
            _ => None,
        }
    }

    pub fn handle_nack(&self, missing_seqs: &[u16]) -> NackResponse {
        let mut packets = Vec::new();
        let mut force_idr = false;
        for &seq in missing_seqs {
            match self.get_retransmit(seq) {
                Some(pkt) => packets.push(pkt.to_vec()),
                None => force_idr = true,
            }
        }
        NackResponse { packets, force_idr }
    }

    pub fn packetize_video(
        &mut self,
        frame_id: u32,
        pts_ms: u32,
        is_keyframe: bool,
        is_codec_config: bool,
        payload: &[u8],
    ) -> Result<Vec<Vec<u8>>, MediaError> {
        self.packetize_video_with_encoder(
            frame_id,
            pts_ms,
            is_keyframe,
            is_codec_config,
            EncoderKind::Unknown,
            payload,
        )
    }

    pub fn packetize_video_with_encoder(
        &mut self,
        frame_id: u32,
        pts_ms: u32,
        is_keyframe: bool,
        is_codec_config: bool,
        encoder: EncoderKind,
        payload: &[u8],
    ) -> Result<Vec<Vec<u8>>, MediaError> {
        let mut base_flags = encoder.flag();
        if is_keyframe {
            base_flags |= MediaFlags::IS_KEYFRAME;
        }
        if is_codec_config {
            base_flags |= MediaFlags::CODEC_CONFIG;
        }
        self.packetize_media(PacketType::Video, base_flags, frame_id, pts_ms, payload)
    }

    pub fn packetize_audio(
        &mut self,
        frame_id: u32,
        pts_ms: u32,
        payload: &[u8],
    ) -> Result<Vec<Vec<u8>>, MediaError> {
        self.packetize_media(
            PacketType::Audio,
            MediaFlags::NONE,
            frame_id,
            pts_ms,
            payload,
        )
    }

    fn packetize_media(
        &mut self,
        pkt_type: PacketType,
        base_flags: u8,
        frame_id: u32,
        pts_ms: u32,
        payload: &[u8],
    ) -> Result<Vec<Vec<u8>>, MediaError> {
        if payload.is_empty() {
            return Err(MediaError::EmptyPayload);
        }
        if payload.len() > MAX_MEDIA_FRAME_BYTES {
            return Err(MediaError::FrameTooLarge(payload.len()));
        }

        let chunks: Vec<&[u8]> = payload.chunks(MAX_MEDIA_PAYLOAD_BYTES).collect();
        let frag_total = chunks.len() as u16;
        let mut packets = Vec::with_capacity(chunks.len());

        for (idx, chunk) in chunks.into_iter().enumerate() {
            let frag_idx = idx as u16;
            let mut flags = base_flags;
            if frag_idx + 1 == frag_total {
                flags |= MediaFlags::END_OF_FRAME;
            }
            let seq_num = self.next_seq;
            self.next_seq = self.next_seq.wrapping_add(1);

            let hdr = MediaHeader {
                pkt_type,
                flags,
                seq_num,
                frame_id,
                pts_ms,
                frag_idx,
                frag_total,
            };

            let mut pkt = Vec::with_capacity(MEDIA_HEADER_LEN + chunk.len());
            pkt.extend_from_slice(&hdr.to_bytes());
            pkt.extend_from_slice(chunk);

            let slot = (seq_num as usize) % RETRANSMIT_BUFFER_CAPACITY;
            self.retransmit_ring[slot] = Some((seq_num, pkt.clone()));
            packets.push(pkt);
        }

        Ok(packets)
    }
}

pub fn make_nack_packet(seq_nums: &[u16]) -> Result<Vec<u8>, MediaError> {
    if seq_nums.is_empty() || seq_nums.len() > MAX_NACK_SEQS {
        return Err(MediaError::InvalidNackPayload(seq_nums.len() * 2));
    }
    let hdr = MediaHeader {
        pkt_type: PacketType::Nack,
        flags: MediaFlags::NONE,
        seq_num: 0,
        frame_id: 0,
        pts_ms: 0,
        frag_idx: 0,
        frag_total: 1,
    };
    let mut pkt = Vec::with_capacity(MEDIA_HEADER_LEN + seq_nums.len() * 2);
    pkt.extend_from_slice(&hdr.to_bytes());
    for &seq in seq_nums {
        pkt.extend_from_slice(&seq.to_be_bytes());
    }
    Ok(pkt)
}

pub fn parse_nack_packet(packet: &[u8]) -> Result<Vec<u16>, MediaError> {
    let hdr = MediaHeader::from_bytes(packet)?;
    if hdr.pkt_type != PacketType::Nack {
        return Err(MediaError::UnknownPacketType(hdr.pkt_type as u8));
    }
    let body = &packet[MEDIA_HEADER_LEN..];
    if body.is_empty() || !body.len().is_multiple_of(2) || body.len() > MAX_NACK_SEQS * 2 {
        return Err(MediaError::InvalidNackPayload(body.len()));
    }
    let seqs = body
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| u16::from_be_bytes([pair[0], pair[1]]))
        .collect();
    Ok(seqs)
}

pub fn make_probe_packet(seq_num: u16, pts_ms: u32) -> Vec<u8> {
    let hdr = MediaHeader {
        pkt_type: PacketType::Probe,
        flags: MediaFlags::NONE,
        seq_num,
        frame_id: 0,
        pts_ms,
        frag_idx: 0,
        frag_total: 1,
    };
    hdr.to_bytes().to_vec()
}

pub fn compute_udp_probe_tag(
    session_token: &str,
    session_id: &str,
    seq_num: u16,
) -> [u8; UDP_PROBE_AUTH_TAG_LEN] {
    let mut msg = Vec::with_capacity(7 + session_id.len() + 2);
    msg.extend_from_slice(b"qs-udp:");
    msg.extend_from_slice(session_id.as_bytes());
    msg.extend_from_slice(&seq_num.to_be_bytes());
    let full = hmac_sha256_bytes(session_token.as_bytes(), &msg);
    let mut tag = [0u8; UDP_PROBE_AUTH_TAG_LEN];
    tag.copy_from_slice(&full[..UDP_PROBE_AUTH_TAG_LEN]);
    tag
}

pub fn make_authenticated_probe_packet(
    seq_num: u16,
    pts_ms: u32,
    session_id: &str,
    session_token: &str,
) -> Vec<u8> {
    let hdr = MediaHeader {
        pkt_type: PacketType::Probe,
        flags: MediaFlags::NONE,
        seq_num,
        frame_id: 0,
        pts_ms,
        frag_idx: 0,
        frag_total: 1,
    };
    let tag = compute_udp_probe_tag(session_token, session_id, seq_num);
    let mut pkt = Vec::with_capacity(MEDIA_HEADER_LEN + UDP_PROBE_AUTH_TAG_LEN);
    pkt.extend_from_slice(&hdr.to_bytes());
    pkt.extend_from_slice(&tag);
    pkt
}

pub fn verify_authenticated_probe_packet(
    packet: &[u8],
    session_id: &str,
    session_token: &str,
) -> bool {
    if packet.len() != MEDIA_HEADER_LEN + UDP_PROBE_AUTH_TAG_LEN {
        return false;
    }
    let Ok(hdr) = MediaHeader::from_bytes(packet) else {
        return false;
    };
    if hdr.pkt_type != PacketType::Probe {
        return false;
    }
    let expected = compute_udp_probe_tag(session_token, session_id, hdr.seq_num);
    let provided = &packet[MEDIA_HEADER_LEN..MEDIA_HEADER_LEN + UDP_PROBE_AUTH_TAG_LEN];
    bool::from(expected.ct_eq(provided))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AssembledFrame {
    pub pkt_type: PacketType,
    pub frame_id: u32,
    pub pts_ms: u32,
    pub is_keyframe: bool,
    pub is_codec_config: bool,
    pub encoder: EncoderKind,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AssembleOutput {
    pub frame: Option<AssembledFrame>,
    pub nack_seqs: Vec<u16>,
    pub request_force_idr: bool,
}

struct InFlightFrame {
    pkt_type: PacketType,
    pts_ms: u32,
    is_keyframe: bool,
    is_codec_config: bool,
    encoder: EncoderKind,
    frag_total: u16,
    fragments: Vec<Option<Vec<u8>>>,
    received_count: u16,
}

pub struct FrameAssembler {
    pub(crate) reception: crate::diagnostics::Reception,
    highest_seq: Option<u16>,
    missing_seqs: HashSet<u16>,
    in_flight: BTreeMap<(u8, u32), InFlightFrame>,
}

impl Default for FrameAssembler {
    fn default() -> Self {
        Self::new()
    }
}

impl FrameAssembler {
    pub fn new() -> Self {
        Self {
            reception: Default::default(),
            highest_seq: None,
            missing_seqs: HashSet::new(),
            in_flight: BTreeMap::new(),
        }
    }

    pub fn push_packet(&mut self, raw: &[u8]) -> Result<AssembleOutput, MediaError> {
        let hdr = MediaHeader::from_bytes(raw)?;
        let body = &raw[MEDIA_HEADER_LEN..];

        if !matches!(hdr.pkt_type, PacketType::Video | PacketType::Audio) {
            return Ok(AssembleOutput::default());
        }
        if hdr.frag_total == 0
            || hdr.frag_total as usize > MAX_MEDIA_FRAGS
            || hdr.frag_idx >= hdr.frag_total
        {
            return Err(MediaError::InvalidFragmentMeta {
                frag_idx: hdr.frag_idx,
                frag_total: hdr.frag_total,
            });
        }

        let mut out = AssembleOutput::default();

        let stats = &mut self.reception;
        stats.packets += 1;
        stats.bytes += raw.len() as u64;
        match self.highest_seq {
            None => {
                self.highest_seq = Some(hdr.seq_num);
            }
            Some(prev_high) => {
                let diff = hdr.seq_num.wrapping_sub(prev_high);
                if diff == 0 {
                    stats.late_or_duplicate += 1;
                } else if diff < 0x8000 {
                    // Forward advance
                    let gap = (diff - 1) as usize;
                    if gap >= RETRANSMIT_BUFFER_CAPACITY {
                        out.request_force_idr = true;
                        stats.discontinuities += 1;
                        stats.expired += self.missing_seqs.len() as u64;
                        stats.incomplete_video += self
                            .in_flight
                            .keys()
                            .filter(|(kind, _)| *kind == PacketType::Video as u8)
                            .count() as u64;
                        self.missing_seqs.clear();
                        self.in_flight.clear();
                    } else {
                        // Expire gaps once they are outside the sender retransmit
                        // ring. A jump >= the ring is a discontinuity, not an
                        // estimate of thousands of lost packets.
                        for n in 1..=diff {
                            let old = prev_high
                                .wrapping_add(n)
                                .wrapping_sub(RETRANSMIT_BUFFER_CAPACITY as u16);
                            if self.missing_seqs.remove(&old) {
                                stats.expired += 1;
                            }
                        }
                        stats.gaps += gap as u64;
                        for offset in 1..diff {
                            let missing = prev_high.wrapping_add(offset);
                            self.missing_seqs.insert(missing);
                            if out.nack_seqs.len() < MAX_NACK_SEQS {
                                out.nack_seqs.push(missing);
                            }
                        }
                    }
                    self.highest_seq = Some(hdr.seq_num);
                } else {
                    // Out-of-order or retransmitted earlier packet
                    if self.missing_seqs.remove(&hdr.seq_num) {
                        stats.recovered += 1;
                    } else {
                        stats.late_or_duplicate += 1;
                    }
                }
            }
        }

        stats.pending = self.missing_seqs.len() as u64;
        let key = (hdr.pkt_type as u8, hdr.frame_id);
        let encoder = if hdr.pkt_type == PacketType::Video {
            EncoderKind::from_flags(hdr.flags)
        } else {
            EncoderKind::Unknown
        };
        let entry = self.in_flight.entry(key).or_insert_with(|| InFlightFrame {
            pkt_type: hdr.pkt_type,
            pts_ms: hdr.pts_ms,
            is_keyframe: (hdr.flags & MediaFlags::IS_KEYFRAME) != 0,
            is_codec_config: (hdr.flags & MediaFlags::CODEC_CONFIG) != 0,
            frag_total: hdr.frag_total,
            encoder,
            fragments: vec![None; hdr.frag_total as usize],
            received_count: 0,
        });

        let idx = hdr.frag_idx as usize;
        if idx < entry.fragments.len() && entry.fragments[idx].is_none() {
            if entry.encoder != encoder {
                entry.encoder = EncoderKind::Unknown;
            }
            entry.fragments[idx] = Some(body.to_vec());
            entry.received_count += 1;
            if (hdr.flags & MediaFlags::IS_KEYFRAME) != 0 {
                entry.is_keyframe = true;
            }
            if (hdr.flags & MediaFlags::CODEC_CONFIG) != 0 {
                entry.is_codec_config = true;
            }
        }

        if entry.received_count == entry.frag_total {
            let completed = self.in_flight.remove(&key).unwrap();
            let total_len: usize = completed
                .fragments
                .iter()
                .filter_map(|f| f.as_ref().map(Vec::len))
                .sum();
            let mut data = Vec::with_capacity(total_len);
            for frag in completed.fragments.into_iter().flatten() {
                data.extend_from_slice(&frag);
            }
            out.frame = Some(AssembledFrame {
                pkt_type: completed.pkt_type,
                frame_id: hdr.frame_id,
                pts_ms: completed.pts_ms,
                is_keyframe: completed.is_keyframe,
                is_codec_config: completed.is_codec_config,
                encoder: completed.encoder,
                data,
            });
        }

        // Evict stale incomplete video frames that lag > 8 frames behind current frame_id
        if hdr.pkt_type == PacketType::Video && hdr.frame_id > 8 {
            let cutoff = hdr.frame_id - 8;
            let stale_keys: Vec<(u8, u32)> = self
                .in_flight
                .keys()
                .copied()
                .filter(|&(pt, fid)| pt == PacketType::Video as u8 && fid < cutoff)
                .collect();
            if !stale_keys.is_empty() {
                stats.incomplete_video += stale_keys.len() as u64;
                for stale in stale_keys {
                    self.in_flight.remove(&stale);
                }
                out.request_force_idr = true;
            }
        }

        Ok(out)
    }
}

#[cfg(test)]
mod reception_tests {
    use super::*;

    #[test]
    fn gaps_recovery_wraparound_and_expiry_are_distinct() {
        let mut rx = FrameAssembler::new();
        let mut packet = MediaPacketizer::new()
            .packetize_audio(0, 0, &[1])
            .unwrap()
            .remove(0);
        for n in [65534u16, 1, 0, 0] {
            packet[4..6].copy_from_slice(&n.to_be_bytes());
            rx.push_packet(&packet).unwrap();
        }
        assert_eq!(rx.reception.gaps, 2);
        assert_eq!(rx.reception.recovered, 1);
        assert_eq!(rx.reception.pending, 1);
        assert_eq!(rx.reception.late_or_duplicate, 1);
        for n in 2u16..=2047 {
            packet[4..6].copy_from_slice(&n.to_be_bytes());
            rx.push_packet(&packet).unwrap();
        }
        assert_eq!(rx.reception.expired, 1);
        assert_eq!(rx.reception.pending, 0);
    }
}
