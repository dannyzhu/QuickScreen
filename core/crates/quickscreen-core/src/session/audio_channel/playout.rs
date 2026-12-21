//! Packet ordering is distinct from the device's adaptive PCM playout queue.
//! Only wait when there is evidence of a hole; a burst in order has no delay.
use super::*;
pub(super) struct Playout {
    pub decoder: Option<opus::Decoder>,
    waiting: Vec<(Instant, Record)>,
    next: Option<u32>,
    last: Option<(Instant, u32)>,
    last_pts: u32,
    wait_ms: u64,
}
impl Playout {
    pub fn new(opus: bool) -> Self {
        let decoder = if opus {
            opus::Decoder::new(48000, opus::Channels::Stereo).ok()
        } else {
            None
        };
        Self {
            decoder,
            waiting: Vec::new(),
            next: None,
            last: None,
            last_pts: 0,
            wait_ms: 8,
        }
    }
    pub fn deadline(&self) -> Option<Instant> {
        self.waiting
            .iter()
            .map(|(t, _)| *t)
            .min()
            .map(|t| t + Duration::from_millis(self.wait_ms))
    }
    pub fn insert(&mut self, r: Record, now: Instant, stats: &mut AudioStats) {
        if r.profile.is_none() {
            self.next = Some(r.id);
        }
        let expected = *self.next.get_or_insert(r.id);
        let distance = r.id.wrapping_sub(expected);
        if distance > i32::MAX as u32 || self.waiting.iter().any(|(_, v)| v.id == r.id) {
            stats.rx_audio_late += 1;
            return;
        }
        if distance > 0 {
            stats.rx_audio_reordered += 1;
        }
        if let Some((prev, pts)) = self.last {
            let interval = r.pts.wrapping_sub(pts);
            if interval > 0 && interval <= 500 {
                let delta =
                    (now.duration_since(prev).as_micros() as u64).abs_diff(interval as u64 * 1000);
                stats.audio_jitter_us = (15 * stats.audio_jitter_us + delta.min(500_000)) / 16;
                self.wait_ms = (7 + stats.audio_jitter_us * 2 / 1000).min(28);
            }
        }
        stats.audio_jitter_buffer_ms = self.wait_ms;
        self.last = Some((now, r.pts));
        self.waiting.push((now, r));
    }
    pub fn pop(&mut self, now: Instant, stats: &mut AudioStats) -> Option<(u32, u32, Vec<u8>)> {
        let expected = self.next?;
        let (i, (_, front)) = self
            .waiting
            .iter()
            .enumerate()
            .min_by_key(|(_, (_, v))| v.id.wrapping_sub(expected))?;
        let gap = front.id.wrapping_sub(expected);
        let mut id = expected;
        let (pts, data) = if gap > 0 {
            if self.waiting.len() < 8 && self.deadline()? > now {
                return None;
            }
            // Never synthesize an unbounded silence on reconnect or discontinuity.
            let skipped = gap.saturating_sub(5);
            id = id.wrapping_add(skipped);
            stats.audio_gaps += 1 + skipped as u64;
            stats.rx_audio_plc += 1;
            (self.last_pts.wrapping_add((skipped + 1) * 10), vec![])
        } else {
            let (_, r) = self.waiting.swap_remove(i);
            if r.profile.is_none() {
                self.next = Some(id.wrapping_add(1));
                self.last_pts = r.pts;
                return Some((id, r.pts, r.payload));
            }
            (r.pts, r.payload)
        };
        self.next = Some(id.wrapping_add(1));
        self.last_pts = pts;
        let mut samples = [0i16; 960];
        let start = Instant::now();
        let decoder = self.decoder.as_mut()?;
        if !matches!(decoder.decode(&data, &mut samples, false), Ok(480)) {
            stats.audio_decode_errors += 1;
            samples.fill(0);
            if !matches!(decoder.decode(&[], &mut samples, false), Ok(480)) {
                samples.fill(0);
            }
        }
        stats.audio_decode_us = start.elapsed().as_micros() as u64;
        let pcm = samples.iter().flat_map(|s| s.to_le_bytes()).collect();
        Some((id, pts, pcm))
    }
}
