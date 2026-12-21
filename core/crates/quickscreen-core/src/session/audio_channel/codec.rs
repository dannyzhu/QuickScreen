use super::Record;
use opus::{Application, Bandwidth, Bitrate, Channels, Encoder};

pub(super) const RATES: [u32; 4] = [16000, 24000, 32000, 48000];
pub(super) const KBPS: [u32; 4] = [48, 80, 112, 160];
const SAMPLES: usize = 960; // 10ms at 48 kHz, interleaved stereo

pub(super) struct Packetizer {
    codec: Encoder,
    profile: usize,
    filter: Decimator,
    pending: Vec<i16>,
    first_pts: u32,
    next_id: Option<u32>,
    latency_ms: u32,
}

impl Packetizer {
    pub(super) fn new(hz: u32) -> Option<Self> {
        let profile = RATES.iter().position(|&rate| rate == hz)?;
        // Opus has no 32 kHz API rate. SWB has the same 16 kHz audio bandwidth.
        let input = if hz == 32000 { 48000 } else { hz };
        let mut codec = Encoder::new(input, Channels::Stereo, Application::LowDelay).ok()?;
        codec.set_complexity(6).ok()?;
        codec
            .set_bitrate(Bitrate::Bits((KBPS[profile] * 1000) as i32))
            .ok()?;
        codec.set_vbr_constraint(true).ok()?;
        if hz == 32000 {
            codec.set_bandwidth(Bandwidth::Superwideband).ok()?;
        }
        let latency_ms = (codec.get_lookahead().ok()? as u32 * 1000 + input / 2) / input;
        Some(Self {
            codec,
            profile,
            filter: Decimator::new((48000 / input) as usize),
            pending: Vec::with_capacity(SAMPLES),
            first_pts: 0,
            next_id: None,
            latency_ms,
        })
    }

    pub(super) fn change_profile(&mut self, hz: u32) -> bool {
        let Some(mut replacement) = Self::new(hz) else {
            return false;
        };
        replacement.next_id = self.next_id;
        replacement.first_pts = self.first_pts;
        std::mem::swap(&mut self.pending, &mut replacement.pending);
        *self = replacement;
        true
    }

    pub(super) fn push(&mut self, id: u32, pts: u32, pcm: &[u8]) -> Option<Vec<Record>> {
        let first = self.next_id.is_none();
        let next = self.next_id.get_or_insert(id);
        if first && pcm.len() < SAMPLES * 2 {
            // Deliver the first short hardware callback immediately, even for a
            // one-shot sound. Subsequent callbacks are coalesced to 10 ms.
            *next = next.wrapping_add(1);
            return Some(vec![Record::raw(id, pts, pcm)]);
        }
        let expected = self
            .first_pts
            .wrapping_add((self.pending.len() / 96) as u32);
        if self.pending.is_empty() || (pts.wrapping_sub(expected) as i32).unsigned_abs() > 15 {
            self.pending.clear();
            self.first_pts = pts;
        }
        let mut out = Vec::new();
        for pair in pcm.chunks_exact(2) {
            self.pending.push(i16::from_le_bytes([pair[0], pair[1]]));
            if self.pending.len() == SAMPLES {
                let mut payload = vec![0; 1100];
                let samples = self.filter.process(&self.pending);
                let n = self.codec.encode(samples, &mut payload).ok()?;
                payload.truncate(n);
                out.push(Record {
                    id: *next,
                    pts: self.first_pts.saturating_sub(self.latency_ms),
                    profile: Some(self.profile),
                    payload,
                });
                self.first_pts = self.first_pts.wrapping_add(10);
                *next = next.wrapping_add(1);
                self.pending.clear();
            }
        }
        Some(out)
    }
}

// Stateful windowed-sinc low pass. Only compute the samples actually consumed
// by the 16/24 kHz encoder; keep the two channels and history independent.
const TAPS: usize = 81;
struct Decimator {
    step: usize,
    taps: [f32; TAPS],
    history: [f32; SAMPLES + 2 * TAPS],
    out: [i16; SAMPLES],
}
impl Decimator {
    fn new(step: usize) -> Self {
        let mut taps = [0.; TAPS];
        let cutoff = 0.46 / step as f64;
        for (i, x) in taps.iter_mut().enumerate() {
            let t = i as f64 - (TAPS / 2) as f64;
            let w = std::f64::consts::PI * t;
            let sinc = if t == 0. {
                2. * cutoff
            } else {
                (2. * cutoff * w).sin() / w
            };
            *x = (sinc * (0.5 + 0.5 * (w / (TAPS / 2) as f64).cos())) as f32;
        }
        let sum = taps.iter().sum::<f32>();
        for tap in &mut taps {
            *tap /= sum;
        }
        Self {
            step,
            taps,
            history: [0.; SAMPLES + 2 * TAPS],
            out: [0; SAMPLES],
        }
    }
    fn process<'a>(&'a mut self, samples: &'a [i16]) -> &'a [i16] {
        if self.step == 1 {
            return samples;
        }
        for (dst, &s) in self.history[2 * TAPS..].iter_mut().zip(samples) {
            *dst = s as f32;
        }
        for (i, pair) in self.out[..SAMPLES / self.step]
            .chunks_exact_mut(2)
            .enumerate()
        {
            let start = 2 + i * 2 * self.step;
            let mut left = 0.;
            let mut right = 0.;
            for (v, &c) in self.history[start..].chunks_exact(2).zip(&self.taps) {
                left += c * v[0];
                right += c * v[1];
            }
            pair[0] = left.round() as i16;
            pair[1] = right.round() as i16;
        }
        self.history.copy_within(SAMPLES.., 0);
        &self.out[..SAMPLES / self.step]
    }
}
