//! Numeric diagnostics only. These types cross the control link and can be
//! persisted by a diagnostic sender. Never add identifiers or arbitrary text.
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DisplaySample {
    pub frame_id: u32,
    pub pts_ms: u32,
    pub age_us: u64,
    pub input_wait_us: u64,
    pub decode_us: u64,
    pub callback_us: Option<u64>,
    pub surface_us: Option<u64>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecoderSample {
    pub hardware: Option<bool>,
    pub input: u64,
    pub released: u64,
    #[serde(default)]
    pub presentation_skips: u64,
    pub rendered_callbacks: u64,
    pub dropped: u64,
    pub pli: u64,
    pub decode_avg_us: u64,
    pub jitter_us: u64,
    pub frame: Option<DisplaySample>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyframe: Option<DisplaySample>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Reception {
    pub packets: u64,
    pub bytes: u64,
    pub gaps: u64,
    pub recovered: u64,
    pub expired: u64,
    pub pending: u64,
    pub late_or_duplicate: u64,
    pub discontinuities: u64,
    pub incomplete_video: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiverReport {
    pub elapsed_us: u64,
    pub media: Reception,
    pub nack_requested: u64,
    pub force_idr: u64,
    pub video_bytes: u64,
    pub video_frames: u64,
    pub decoder_age_us: u64,
    pub decoder: DecoderSample,
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct Transmission {
    pub packets: u64,
    pub bytes: u64,
    pub nack_received: u64,
    pub retransmitted: u64,
    pub retransmit_misses: u64,
    pub send_errors: u64,
}

#[derive(Default)]
pub(crate) struct TxCounters {
    pressure: AtomicU64,
    packets: AtomicU64,
    bytes: AtomicU64,
    nack_received: AtomicU64,
    retransmitted: AtomicU64,
    retransmit_misses: AtomicU64,
    send_errors: AtomicU64,
}

impl TxCounters {
    pub fn signal_pressure(&self) {
        self.pressure.fetch_add(1, Relaxed);
    }

    pub fn pressure(&self) -> u64 {
        self.pressure.load(Relaxed)
    }

    pub fn nack(&self, count: usize, found: usize) {
        if count > 0 {
            self.signal_pressure();
        }
        self.nack_received.fetch_add(count as u64, Relaxed);
        self.retransmit_misses
            .fetch_add(count.saturating_sub(found) as u64, Relaxed);
    }

    pub fn sent(&self, size: usize, retry: bool, ok: bool) {
        if ok {
            self.packets.fetch_add(1, Relaxed);
            self.bytes.fetch_add(size as u64, Relaxed);
            if retry {
                self.retransmitted.fetch_add(1, Relaxed);
            }
        } else {
            self.signal_pressure();
            self.send_errors.fetch_add(1, Relaxed);
        }
    }

    pub fn snapshot(&self) -> Transmission {
        Transmission {
            packets: self.packets.load(Relaxed),
            bytes: self.bytes.load(Relaxed),
            nack_received: self.nack_received.load(Relaxed),
            retransmitted: self.retransmitted.load(Relaxed),
            retransmit_misses: self.retransmit_misses.load(Relaxed),
            send_errors: self.send_errors.load(Relaxed),
        }
    }
}
