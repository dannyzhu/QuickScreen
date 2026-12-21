//! Windows software encoder load control. The user's desktop and selected
//! preset stay untouched. Rate changes preserve encoder reference pictures.
use quickscreen_win_kit::{qs_video_policy_step_with_rate, VideoCaptureConfig, VideoPolicy};

// Keep small Windows timer overruns from permanently shifting capture.
// Rebase after stalls so the encoder never has to process a catch-up burst.
pub(crate) fn next_delay(fps: u32, late: std::time::Duration) -> std::time::Duration {
    let period = std::time::Duration::from_nanos(1_000_000_000 / fps.clamp(1, 120) as u64);
    if late <= period / 8 {
        period - late
    } else {
        period
    }
}

/// One late copy may be replaced if WGC has a newer frame. Always finish
/// the next copy, even if the virtual GPU is continuously overloaded.
pub(crate) fn may_replace_readback(fps: u32, elapsed: std::time::Duration, replaced: bool) -> bool {
    !replaced && elapsed >= std::time::Duration::from_micros(600_000 / u64::from(fps.clamp(1, 120)))
}

#[derive(Default)]
pub(crate) struct SoftwareLoad {
    state: VideoPolicy,
    pub fixed_fps: u32,
}

/// Capture owns one spare buffer so it can replace stale NV12 *before* encode.
/// Encoded reference pictures always go through the normal send queue.
pub(crate) struct LatestInput<T> {
    state: std::sync::Mutex<(Option<T>, bool)>,
    ready: std::sync::Condvar,
}
impl<T> Default for LatestInput<T> {
    fn default() -> Self {
        Self {
            state: std::sync::Mutex::new((None, false)),
            ready: Default::default(),
        }
    }
}
impl<T> LatestInput<T> {
    pub fn replace(&self, input: T) -> Option<T> {
        let old = self.state.lock().unwrap().0.replace(input);
        self.ready.notify_one();
        old
    }
    pub fn take(&self) -> Option<T> {
        let guard = self.state.lock().unwrap();
        self.ready
            .wait_while(guard, |(input, closed)| input.is_none() && !*closed)
            .unwrap()
            .0
            .take()
    }
    pub fn close(&self) {
        self.state.lock().unwrap().1 = true;
        self.ready.notify_all();
    }
}

impl SoftwareLoad {
    pub fn apply_profile(&self, timing: &mut quickscreen_win_kit::FrameTiming) {
        timing.fixed_fps = self.fixed_fps;
        timing.gop_frames = self.state.gop_frames;
        timing.min_qp = quickscreen_win_kit::qs_video_min_qp(self.state);
    }

    pub fn step(
        &mut self,
        requested: &VideoCaptureConfig,
        bitrate: u32,
        auto: bool,
        work_us: u64,
        key_bytes: u32,
    ) -> VideoCaptureConfig {
        let mut c = requested.clone();
        let high = c.width.max(c.height) > 1920 || c.width.min(c.height) > 1080;
        self.state = qs_video_policy_step_with_rate(
            self.state,
            c.fps,
            bitrate,
            high.into(),
            auto.into(),
            work_us,
            key_bytes,
            self.fixed_fps,
        );
        c.fps = self.state.fps;
        c.bitrate_kbps = self.state.bitrate_kbps;
        let short_edge = c.width.min(c.height);
        if self.state.reduced != 0 && short_edge > 1080 {
            let scale = |dimension: u32| {
                (f64::from(dimension) * 540. / f64::from(short_edge)).round() as u32 * 2
            };
            c.width = scale(c.width);
            c.height = scale(c.height);
        }
        c
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quickscreen_win_kit::{StreamQualityTier, VideoCodec};

    fn preset() -> VideoCaptureConfig {
        VideoCaptureConfig {
            width: 3840,
            height: 2160,
            fps: 60,
            codec: VideoCodec::H264,
            quality_tier: StreamQualityTier::High,
            bitrate_kbps: 42000,
        }
    }

    #[test]
    fn busy_encoder_keeps_latest_input_and_recycles_older_plane() {
        let slot = LatestInput::default();
        assert_eq!(slot.replace(1), None);
        assert_eq!(slot.take(), Some(1));
        assert_eq!(slot.replace(2), None);
        assert_eq!(slot.replace(3), Some(2));
        assert_eq!(slot.take(), Some(3));
        slot.replace(4);
        slot.close();
        assert_eq!(slot.take(), Some(4));
        assert_eq!(slot.take(), None);
    }

    #[test]
    fn readback_allows_one_superseded_picture_but_no_starvation() {
        use std::time::Duration;
        assert!(!may_replace_readback(20, Duration::from_millis(8), false));
        assert!(may_replace_readback(20, Duration::from_millis(35), false));
        assert!(!may_replace_readback(20, Duration::from_millis(95), true));
    }

    #[test]
    fn capture_deadline_corrects_only_small_overruns() {
        use std::time::Duration as D;
        assert_eq!(next_delay(20, D::from_millis(2)), D::from_millis(48));
        assert_eq!(next_delay(20, D::from_millis(80)), D::from_millis(50));
    }

    #[test]
    fn profile_tracks_large_idrs_without_lowering_dimensions() {
        let mut load = SoftwareLoad::default();
        let mut profile = quickscreen_win_kit::FrameTiming::default();
        for (size, qp) in [
            (0, 0),
            (2059000, 0),
            (2059000, 20),
            (2059000, 20),
            (2059000, 24),
            (120000, 20),
            (120000, 0),
        ] {
            let c = load.step(&preset(), 24000, false, 33000, size);
            load.apply_profile(&mut profile);
            assert_eq!((c.width, c.height, profile.min_qp), (3840, 2160, qp));
            assert_eq!(
                profile.gop_frames,
                c.fps
                    * match qp {
                        0 => 4,
                        20 => 6,
                        _ => 8,
                    }
            );
        }
    }

    #[test]
    fn sustained_moderate_work_targets_twenty_fps() {
        let mut load = SoftwareLoad::default();
        let c = run(&mut load, &preset(), 100, 46);
        assert_eq!((c.width, c.height, c.fps), (3840, 2160, 20));
    }

    fn run(
        load: &mut SoftwareLoad,
        p: &VideoCaptureConfig,
        frames: usize,
        ms: u64,
    ) -> VideoCaptureConfig {
        for _ in 0..frames {
            load.step(p, p.bitrate_kbps, false, ms * 1000, 0);
        }
        load.step(p, p.bitrate_kbps, false, 0, 0)
    }

    #[test]
    fn default_keeps_4k_under_sustained_vm_load() {
        let c = run(&mut SoftwareLoad::default(), &preset(), 500, 107);
        assert_eq!((c.width, c.height, c.fps), (3840, 2160, 15));
    }

    #[test]
    fn opt_in_holds_at_hd_and_restores_on_disable() {
        let mut load = SoftwareLoad::default();
        let p = preset();
        for n in 1..=320 {
            let c = load.step(&p, p.bitrate_kbps, true, 107000, 0);
            assert_eq!(c.width, if n < 160 { 3840 } else { 1920 });
        }
        let c = load.step(&p, 3000, false, 0, 0);
        assert_eq!((c.width, c.height, c.bitrate_kbps), (3840, 2160, 3000));
    }

    #[test]
    fn software_fallback_keeps_short_edge_and_desktop_aspect() {
        for (width, height, expected) in [
            (3440, 1440, (2580, 1080)),
            (1440, 3440, (1080, 2580)),
            (2560, 1600, (1728, 1080)),
            (3840, 1080, (3840, 1080)),
        ] {
            let mut load = SoftwareLoad::default();
            let source = VideoCaptureConfig {
                width,
                height,
                ..preset()
            };
            for _ in 0..200 {
                load.step(&source, 2500, true, 120000, 0);
            }
            let c = load.step(&source, 2500, true, 0, 0);
            assert_eq!((c.width, c.height), expected);
        }
    }

    #[test]
    fn smaller_or_portrait_sources_keep_their_limits() {
        for (w, h) in [(1920, 1080), (1080, 1920), (720, 1280), (2160, 3840)] {
            let p = VideoCaptureConfig {
                width: w,
                height: h,
                fps: 12,
                ..preset()
            };
            let mut load = SoftwareLoad::default();
            for _ in 0..200 {
                load.step(&p, 2500, true, 120000, 0);
            }
            let c = load.step(&p, 2500, true, 0, 0);
            assert_eq!(
                (c.width, c.height, c.fps, c.bitrate_kbps),
                (
                    w.min(if w < h { 1080 } else { 1920 }),
                    h.min(if w < h { 1920 } else { 1080 }),
                    12,
                    2500
                )
            );
        }
    }

    #[test]
    fn transient_stalls_do_not_reduce_dimensions() {
        let mut l = SoftwareLoad::default();
        for i in 0..512 {
            let cost = if i % 32 < 16 { 100000 } else { 18000 };
            let c = l.step(&preset(), 36000, true, cost, 0);
            assert_eq!((c.width, c.fps), (3840, 30));
        }
    }
}
