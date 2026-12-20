//! Desktop software encoder control. Window samples are real pictures only.
//! With capture and encoding overlapping, the slower stage sets throughput.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct VideoPolicy {
    pub fps: u32,
    pub reduced: u32,
    pub bitrate_kbps: u32,
    pub burst_bytes: u32,
    pub gop_frames: u32,
    auto: u32,
    samples: u32,
    late: u32,
    fast: u32,
    slow_windows: u32,
    fast_windows: u32,
    oversized: u32,
    penalty: u32,
}

const RATES: [u32; 4] = [30, 24, 20, 15];

pub fn burst_budget(bitrate_kbps: u32) -> u32 {
    (bitrate_kbps.saturating_mul(1000) / 24).max(64 * 1024)
}

impl VideoPolicy {
    fn reset(&mut self) {
        self.samples = 0;
        self.late = 0;
        self.fast = 0;
        self.slow_windows = 0;
        self.fast_windows = 0;
    }

    fn observe(&mut self, us: u64, ceiling: u32, large: bool) {
        let faster = RATES
            .iter()
            .copied()
            .rev()
            .find(|&r| r > self.fps)
            .unwrap_or(ceiling)
            .min(ceiling);
        self.samples += 1;
        self.late += u32::from(us.saturating_mul(self.fps as u64) > 1_000_000);
        // Leave 5% headroom when probing 24 fps again. Keep the wider
        // margin for the more expensive 30 fps transition.
        let recovering = matches!((self.fps, faster), (15, 20) | (20, 24));
        let limit = if recovering { 950_000 } else { 900_000 };
        self.fast += u32::from(us.saturating_mul(faster as u64) <= limit);
        if self.samples < 16 {
            return;
        }
        self.slow_windows = if self.late >= 12 {
            self.slow_windows + 1
        } else {
            0
        };
        // Six-window rolling history. A single slow interval at 15 fps
        // should not cost another six windows once capacity returns.
        let fast = self.fast >= 14 || (recovering && self.fast == 13);
        self.fast_windows = ((self.fast_windows << 1) | u32::from(fast)) & 63;
        let can_recover = self.fast_windows == 63
            || (self.fps == 15 && fast && self.fast_windows.count_ones() >= 5);
        let locked = self.auto >> 1 != 0;
        self.samples = 0;
        self.late = 0;
        self.fast = 0;
        if !locked && self.slow_windows >= 2 && self.fps > 15 {
            self.fps = RATES.iter().copied().find(|&r| r < self.fps).unwrap_or(15);
        } else if self.slow_windows >= 4 && large && (self.auto & 1) != 0 && self.reduced == 0 {
            self.reduced = 1;
        } else if !locked && can_recover && faster > self.fps && self.reduced == 0 {
            self.fps = faster;
        } else {
            self.slow_windows = self.slow_windows.min(4);
            return;
        }
        self.reset();
    }
}

/// State is passed by value across Swift/C. Zero work refreshes settings without
/// counting an idle frame. Keyframe feedback never truncates a bitstream.
#[no_mangle]
pub extern "C" fn qs_video_policy_step(
    state: VideoPolicy,
    requested_fps: u32,
    bitrate_kbps: u32,
    above_hd: u8,
    auto: u8,
    work_us: u64,
    keyframe_bytes: u32,
) -> VideoPolicy {
    qs_video_policy_step_with_rate(
        state,
        requested_fps,
        bitrate_kbps,
        above_hd,
        auto,
        work_us,
        keyframe_bytes,
        0,
    )
}

#[no_mangle]
pub extern "C" fn qs_video_policy_step_with_rate(
    mut state: VideoPolicy,
    requested_fps: u32,
    bitrate_kbps: u32,
    above_hd: u8,
    auto: u8,
    work_us: u64,
    keyframe_bytes: u32,
    fixed: u32,
) -> VideoPolicy {
    let ceiling = requested_fps.clamp(1, 30);
    let large = above_hd != 0;
    let fixed = if RATES.contains(&fixed) { fixed } else { 0 };
    // Keep the public by-value layout unchanged. Bit 0 is resize permission.
    let mode = (fixed << 1) | u32::from(auto != 0);
    if state.fps == 0 || (state.auto >> 1) != fixed {
        state.fps = ceiling;
    }
    state.fps = if fixed == 0 { state.fps } else { fixed }.min(ceiling);
    if state.auto != mode {
        state.auto = mode;
        state.reset();
    }
    let previous_size = state.reduced;
    if state.auto & 1 == 0 || !large {
        state.reduced = 0;
    }
    if work_us != 0 {
        state.observe(work_us, ceiling, large);
    }
    let high = large && state.reduced == 0;
    let max = if high {
        24_000
    } else if state.fps <= 15 {
        8_000
    } else {
        14_000
    };
    if previous_size != state.reduced {
        state.oversized = 0;
        state.penalty = 0;
    } else if keyframe_bytes != 0 && state.burst_bytes != 0 {
        if keyframe_bytes > state.burst_bytes.saturating_mul(3) / 2 {
            state.oversized += 1;
            if state.oversized >= 2 {
                state.penalty = (state.penalty + 1).min(3);
                state.oversized = 0;
            }
        } else {
            state.oversized = 0;
            if keyframe_bytes < state.burst_bytes / 2 {
                state.penalty = state.penalty.min(2).saturating_sub(1);
            }
        }
    }
    let target = bitrate_kbps.clamp(500, max);
    state.bitrate_kbps = (target * (8 - state.penalty.min(2)) / 8).max(500);
    state.burst_bytes = burst_budget(state.bitrate_kbps);
    state.gop_frames = state.fps
        * if high {
            if state.penalty >= 3 {
                12
            } else {
                4 + 2 * state.penalty
            }
        } else {
            2
        };
    state
}

/// Restrict excessive precision only after repeated high-resolution
/// overshoots. Recovery and user-requested IDRs still bypass the GOP timer.
#[no_mangle]
pub extern "C" fn qs_video_min_qp(state: VideoPolicy) -> u32 {
    if state.fps == 0 || state.gop_frames <= state.fps.saturating_mul(4) {
        return 0;
    }
    if state.penalty >= 2 {
        24
    } else {
        20
    }
}

/// Count pictures since the last actual IDR, excluding codec configuration.
#[no_mangle]
pub extern "C" fn qs_video_refresh_due(distance: u32, interval: u32) -> bool {
    interval != 0 && distance >= interval
}

#[cfg(test)]
mod tests {
    use super::*;
    fn run(mut s: VideoPolicy, n: usize, work: u64) -> VideoPolicy {
        for _ in 0..n {
            s = qs_video_policy_step(s, 60, 36000, 1, 1, work, 0);
        }
        s
    }
    #[test]
    fn vmware_recovery_tolerates_isolated_readback_stalls() {
        let mut p = run(VideoPolicy::default(), 64, 65_000);
        assert_eq!(p.fps, 20);
        for _ in 0..8 {
            p = run(p, 13, 35_000);
            p = run(p, 3, 65_000);
        }
        assert_eq!((p.fps, p.reduced), (24, 0));
        // 44 ms does not sustain 24 fps.
        p = run(p, 32, 44_000);
        assert_eq!(run(p, 240, 44_000).fps, 20);
    }

    #[test]
    fn dynamic_refresh_uses_actual_last_picture_and_new_interval() {
        assert!(!qs_video_refresh_due(80, 120));
        assert!(qs_video_refresh_due(120, 120));
        assert!(!qs_video_refresh_due(120, 160));
        assert!(qs_video_refresh_due(161, 160));
        assert!(!qs_video_refresh_due(500, 0));
    }

    #[test]
    fn recovers_from_fifteen_despite_a_single_slow_window() {
        let mut p = run(VideoPolicy::default(), 96, 65_000);
        assert_eq!(p.fps, 15);
        for i in 0..6 {
            p = run(p, 16, if i == 2 { 55_000 } else { 46_000 });
        }
        assert_eq!((p.fps, p.reduced), (20, 0));
        assert_eq!(run(p, 192, 54_000).fps, 15);
    }

    #[test]
    fn fixed_rates_hold_under_load_respect_source_and_allow_auto_again() {
        for rate in [15, 20, 24, 30] {
            let mut p = VideoPolicy::default();
            for _ in 0..200 {
                p = qs_video_policy_step_with_rate(p, 60, 24_000, 1, 0, 110_000, 0, rate);
                assert_eq!((p.fps, p.reduced), (rate, 0));
            }
            let limited = qs_video_policy_step_with_rate(p, 12, 24_000, 1, 0, 0, 0, rate);
            assert_eq!(limited.fps, 12);
            assert_eq!(
                qs_video_policy_step_with_rate(p, 60, 24_000, 1, 0, 0, 0, 0).fps,
                30
            );
            for _ in 0..64 {
                p = qs_video_policy_step_with_rate(p, 60, 24_000, 1, 1, 110_000, 0, rate);
            }
            assert_eq!((p.fps, p.reduced), (rate, 1));
        }
    }

    #[test]
    fn steps_down_and_recovers_with_hysteresis() {
        let mut p = run(VideoPolicy::default(), 1, 0);
        assert_eq!(p.fps, 30);
        for fps in [24, 20, 15] {
            p = run(p, 32, 90_000);
            assert_eq!((p.fps, p.reduced), (fps, 0));
        }
        for fps in [20, 24, 30] {
            p = run(p, 96, 24_000);
            assert_eq!(p.fps, fps);
        }
        assert_eq!(run(p, 1000, 0), p);
    }
    #[test]
    fn vmware_bursts_back_off_and_recover_without_resizing() {
        let mut s = run(VideoPolicy::default(), 32, 35_000);
        for n in 1..=4 {
            s = qs_video_policy_step(s, 60, 36_000, 1, 0, 0, 2_059_000);
            assert_eq!(s.gop_frames, (4 + 2 * (n / 2)) * 24);
            assert_eq!(qs_video_min_qp(s), [0, 0, 20, 20, 24][n as usize]);
            assert_eq!((s.fps, s.reduced), (24, 0));
        }
        for _ in 0..2 {
            s = qs_video_policy_step(s, 60, 36_000, 1, 0, 0, 200_000);
        }
        assert_eq!((s.gop_frames, s.bitrate_kbps), (96, 24000));
        assert_eq!(qs_video_min_qp(s), 0);
    }

    #[test]
    fn persistent_bursts_extend_period_without_more_bitrate_loss() {
        let mut s = run(VideoPolicy::default(), 1, 0);
        for _ in 0..6 {
            s = qs_video_policy_step(s, 60, 24_000, 1, 1, 0, 2_138_084);
        }
        assert_eq!((s.bitrate_kbps, s.gop_frames), (18_000, 360));
        assert_eq!(qs_video_min_qp(s), 24);
    }

    #[test]
    fn oversized_idrs_tighten_budget_with_a_floor_and_recover() {
        let mut s = run(VideoPolicy::default(), 1, 0);
        assert_eq!((s.burst_bytes, s.gop_frames), (1_000_000, 120));
        for expected in [24000, 21000, 21000, 18000, 18000, 18000] {
            s = qs_video_policy_step(s, 60, 36000, 1, 1, 0, 2_200_000);
            assert_eq!(s.bitrate_kbps, expected);
        }
        s = qs_video_policy_step(s, 60, 36000, 1, 1, 0, 120_000);
        assert_eq!(s.bitrate_kbps, 21000);
    }
}
