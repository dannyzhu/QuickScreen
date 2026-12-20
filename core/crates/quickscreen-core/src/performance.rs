//! Desktop-only opt-in trace. All clocks are monotonic; no device identity,
//! wall clock, window title, raw packet, session token or arbitrary peer text.
use crate::diagnostics::{ReceiverReport, Transmission};
use crate::media::EncoderKind;
use crate::session::TransportMode;
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering::Relaxed},
    Mutex,
};
use std::time::{Duration, Instant};

#[derive(Debug, Default, Copy, Clone, Eq, PartialEq, Serialize)]
#[repr(C)]
pub struct FrameTiming {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub codec: u32,
    pub prepare_us: u64,
    pub encode_us: u64,
    pub queue_us: u64,
    pub queue_drops: u64,
    pub cached: u32,
    pub capture_us: u64,
    pub readback_us: u64,
    pub scale_us: u64,
    pub convert_us: u64,
    pub pipeline_wait_us: u64,
    pub target_kbps: u32,
    pub burst_bytes: u32,
    pub pipeline_skips: u64,
    pub gop_frames: u32,
    pub min_qp: u32,
    pub controls_requested: u32,
    pub controls_accepted: u32,
    pub fixed_fps: u32,
    pub scheduler_late_us: u64,
    pub replaced_inputs: u64,
    pub readback_replacements: u64,
    pub encode_thread_cpu_us: Option<u64>,
    pub encoder_workers_requested: u32,
    /// Input request: 0 none, 1 startup, 2 explicit recovery, 3 periodic.
    pub refresh_request: u32,
    pub controls_verified: u32,
}

#[derive(Clone, Copy, Serialize)]
pub(crate) struct Frame {
    pub frame_id: u32,
    pub pts_ms: u32,
    pub encoder: EncoderKind,
    pub timing: FrameTiming,
    pub send_us: u64,
    pub bytes: usize,
    pub keyframe: bool,
    pub pace_us: u64,
    pub spacing_us: u64,
    #[serde(skip)]
    pub start: Instant,
}

#[derive(Default)]
pub(crate) struct Recorder {
    enabled: AtomicBool,
    frames: Mutex<VecDeque<Frame>>,
}

impl Recorder {
    pub fn enabled(&self) -> bool {
        self.enabled.load(Relaxed)
    }

    pub fn record(&self, frame: Frame) {
        if !self.enabled() {
            return;
        }
        let mut q = self.frames.lock().unwrap();
        if q.len() >= 512 {
            q.pop_front();
        }
        q.push_back(frame);
    }

    pub fn set_enabled(&self, value: bool) {
        if self.enabled.swap(value, Relaxed) != value {
            self.frames.lock().unwrap().clear();
        }
    }

    fn recent(&self) -> Vec<Frame> {
        self.frames.lock().unwrap().iter().copied().collect()
    }
}

pub(crate) fn log_dir() -> Option<PathBuf> {
    if cfg!(target_os = "windows") {
        Some(
            PathBuf::from(std::env::var_os("LOCALAPPDATA")?)
                .join("QuickScreen")
                .join("Logs"),
        )
    } else if cfg!(target_os = "macos") {
        Some(PathBuf::from(std::env::var_os("HOME")?).join("Library/Logs/QuickScreen"))
    } else {
        None
    }
}

pub(crate) fn opted_in(dir: &Path) -> bool {
    dir.join("performance.enabled").is_file()
}

pub(crate) fn append(dir: &Path, record: Value) -> std::io::Result<()> {
    if !opted_in(dir) {
        return Ok(());
    }
    let path = dir.join("performance.jsonl");
    if let Ok(info) = fs::symlink_metadata(&path) {
        if !info.is_file() {
            return Ok(());
        }
        if info.len() >= 5 * 1024 * 1024 {
            fs::rename(&path, dir.join("performance.previous.jsonl"))?;
        }
    }
    let mut row = serde_json::to_vec(&record)?;
    row.push(b'\n');
    let mut options = OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .create(true)
        .append(true)
        .open(path)?
        .write_all(&row)
}

#[cfg(unix)]
fn cpu_us() -> Option<u64> {
    unsafe {
        let mut r = std::mem::zeroed::<libc::rusage>();
        if libc::getrusage(libc::RUSAGE_SELF, &mut r) != 0 {
            return None;
        }
        let us = |t: libc::timeval| t.tv_sec as u64 * 1_000_000 + t.tv_usec as u64;
        Some(us(r.ru_utime) + us(r.ru_stime))
    }
}

#[cfg(windows)]
fn cpu_us() -> Option<u64> {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcess() -> isize;
        fn GetProcessTimes(p: isize, c: *mut u64, e: *mut u64, k: *mut u64, u: *mut u64) -> i32;
    }
    let (mut c, mut e, mut k, mut u) = (0, 0, 0, 0);
    unsafe {
        (GetProcessTimes(GetCurrentProcess(), &mut c, &mut e, &mut k, &mut u) != 0)
            .then_some((k + u) / 10)
    }
}

#[cfg(windows)]
fn system_times() -> Option<(u64, u64)> {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetSystemTimes(idle: *mut u64, kernel: *mut u64, user: *mut u64) -> i32;
    }
    let (mut idle, mut kernel, mut user) = (0u64, 0u64, 0u64);
    // Windows kernel time already includes idle time.
    unsafe {
        (GetSystemTimes(&mut idle, &mut kernel, &mut user) != 0).then_some((idle, kernel + user))
    }
}

#[cfg(target_os = "macos")]
fn system_times() -> Option<(u64, u64)> {
    // One host send right for the lifetime of the process, not one per sample.
    static HOST: std::sync::OnceLock<libc::mach_port_t> = std::sync::OnceLock::new();
    extern "C" {
        fn mach_host_self() -> libc::mach_port_t;
    }
    let host = *HOST.get_or_init(|| unsafe { mach_host_self() });
    let mut ticks = [0i32; 4];
    let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
    let rc = unsafe {
        libc::host_statistics(
            host,
            libc::HOST_CPU_LOAD_INFO,
            ticks.as_mut_ptr(),
            &mut count,
        )
    };
    if rc != 0 || count != 4 {
        return None;
    }
    let ticks = ticks.map(|x| x as u32 as u64);
    Some((ticks[libc::CPU_STATE_IDLE as usize], ticks.iter().sum()))
}

#[cfg(not(any(windows, target_os = "macos")))]
fn system_times() -> Option<(u64, u64)> {
    None
}

fn cpu_percent(previous: (u64, u64), current: (u64, u64)) -> Option<f64> {
    let total = current.1.checked_sub(previous.1)?;
    let busy = total.checked_sub(current.0.checked_sub(previous.0)?)?;
    (total > 0).then(|| busy as f64 * 100.0 / total as f64)
}

fn summary(mut values: Vec<u64>) -> Value {
    if values.is_empty() {
        return Value::Null;
    }
    values.sort_unstable();
    json!({"median": values[values.len()/2], "p95":values[(values.len()*95-1)/100], "max":values.last()})
}

fn correlate(frames: &[Frame], report: &ReceiverReport, midpoint: Instant) -> Option<Value> {
    let sample = report.decoder.frame.as_ref()?;
    correlate_sample(frames, report, midpoint, sample)
}

fn correlate_sample(
    frames: &[Frame],
    report: &ReceiverReport,
    midpoint: Instant,
    sample: &crate::diagnostics::DisplaySample,
) -> Option<Value> {
    let age = sample.age_us.checked_add(report.decoder_age_us)?;
    if age > 3_000_000 {
        return None;
    }
    let f = frames
        .iter()
        .rev()
        .find(|f| f.pts_ms == sample.pts_ms && f.frame_id == sample.frame_id)?;
    // Time from send API entry to JNI delivery includes pacing, reassembly and TV polling.
    let since_send = midpoint.checked_duration_since(f.start)?.as_micros() as i64;
    let delivery = since_send - age as i64;
    if delivery < 0 {
        return None;
    }
    let t = f.timing;
    let total = sample.surface_us.and_then(|surface| {
        if t.encode_us == 0 {
            return None;
        }
        (delivery as u64)
            .checked_add(t.prepare_us)?
            .checked_add(t.encode_us)?
            .checked_add(t.queue_us)?
            .checked_add(sample.input_wait_us)?
            .checked_add(sample.decode_us)?
            .checked_add(surface)
    });
    Some(json!({"sender":f, "send_to_tv_est_us":delivery,"prepare_to_surface_est_us":total}))
}

pub(crate) struct Window {
    last_keyframe: Option<(u32, u32, bool)>,
    trace: u64,
    origin: Instant,
    last: Instant,
    prev_tx: u64,
    prev_rx: Option<(u64, u64)>,
    cpu: Option<u64>,
    system: Option<(u64, u64)>,
}

impl Window {
    pub fn new(tx: Transmission) -> Self {
        let now = Instant::now();
        Self {
            trace: rand::random(),
            last_keyframe: None,
            origin: now,
            last: now,
            prev_tx: tx.bytes,
            prev_rx: None,
            cpu: cpu_us(),
            system: system_times(),
        }
    }

    pub fn row(
        &mut self,
        rec: &Recorder,
        mode: TransportMode,
        tx: Transmission,
        report: Option<ReceiverReport>,
        start: Instant,
        elapsed: Duration,
    ) -> Value {
        let now = start + elapsed;
        let us = now.duration_since(self.last).as_micros().max(1) as u64;
        let frames = rec.recent();
        let window: Vec<_> = frames
            .iter()
            // Long sends can span two windows. Count once, on completion.
            .filter(|f| {
                let end = f.start + Duration::from_micros(f.send_us);
                end >= self.last && end < now
            })
            .collect();
        let tx_mbps = tx.bytes.saturating_sub(self.prev_tx) as f64 * 8.0 / us as f64;
        let system = system_times();
        let system_cpu_pct = self.system.zip(system).and_then(|(p, n)| cpu_percent(p, n));
        self.system = system;
        let cpu = cpu_us();
        let cpu_cores = cpu
            .zip(self.cpu)
            .map(|(n, p)| n.saturating_sub(p) as f64 / us as f64);
        let rx_mbps = report.as_ref().and_then(|r| {
            let (time, bytes) = self.prev_rx.replace((r.elapsed_us, r.media.bytes))?;
            (r.elapsed_us > time && r.media.bytes >= bytes)
                .then(|| (r.media.bytes - bytes) as f64 * 8.0 / (r.elapsed_us - time) as f64)
        });
        let aligned = report
            .as_ref()
            .and_then(|r| correlate(&frames, r, start + elapsed / 2));
        let keyframe_aligned = report.as_ref().and_then(|r| {
            let k = r.decoder.keyframe.as_ref()?;
            let id = (k.frame_id, k.pts_ms, k.surface_us.is_some());
            if self.last_keyframe == Some(id)
                || !frames
                    .iter()
                    .any(|f| f.keyframe && f.frame_id == k.frame_id && f.pts_ms == k.pts_ms)
            {
                return None;
            }
            let result = correlate_sample(&frames, r, start + elapsed / 2, k)?;
            self.last_keyframe = Some(id);
            Some(result)
        });
        self.last = now;
        self.prev_tx = tx.bytes;
        self.cpu = cpu;
        json!({
            "schema":1, "platform":std::env::consts::OS, "trace":format!("{:016x}", self.trace),
            "transport":mode,"elapsed_us":now.duration_since(self.origin).as_micros(),"window_us":us,
            "logical_cpus": std::thread::available_parallelism().ok().map(|n| n.get()),
            "scheduler_late_us":summary(window.iter().filter(|f|f.timing.cached==0).map(|f|f.timing.scheduler_late_us).collect()),
            "encode_thread_cpu_us":summary(window.iter().filter_map(|f|f.timing.encode_thread_cpu_us).collect()),
            "system_cpu_pct":system_cpu_pct,
            "keyframes":window.iter().filter(|f| f.keyframe).count(),
            "keyframe_aligned":keyframe_aligned,
            "largest_keyframe":window.iter().filter(|f| f.keyframe).max_by_key(|f| f.bytes),
            "arch": std::env::consts::ARCH,
            "keyframe_max_bytes":window.iter().filter(|f| f.keyframe).map(|f| f.bytes).max(),
            "udp_pace_us": summary(window.iter().map(|f| f.pace_us).collect()),
            "process_cpu_cores":cpu_cores, "tx":tx, "tx_mbps":tx_mbps, "rx_mbps":rx_mbps,
            "frames":window.len(), "cached":window.iter().filter(|f| f.timing.cached!=0).count(),
            "keyframe_bytes": window.iter().filter(|f| f.keyframe).map(|f| f.bytes).sum::<usize>(),
            "keyframe_send_us":summary(window.iter().filter(|f| f.keyframe).map(|f| f.send_us).collect()),
            "capture_us":summary(window.iter().map(|f| f.timing.capture_us).filter(|&v|v!=0).collect()),
            "readback_us":summary(window.iter().map(|f| f.timing.readback_us).filter(|&v|v!=0).collect()),
            "scale_us":summary(window.iter().map(|f| f.timing.scale_us).filter(|&v|v!=0).collect()),
            "convert_us":summary(window.iter().map(|f| f.timing.convert_us).filter(|&v|v!=0).collect()),
            "pipeline_wait_us":summary(window.iter().map(|f| f.timing.pipeline_wait_us).filter(|&v|v!=0).collect()),
            "prepare_us":summary(window.iter().map(|f| f.timing.prepare_us).collect()),
            "encode_us":summary(window.iter().map(|f| f.timing.encode_us).filter(|&v|v!=0).collect()),
            "queue_us":summary(window.iter().map(|f| f.timing.queue_us).collect()),
            "send_us":summary(window.iter().map(|f| f.send_us).collect()),
            "latest":window.last(), "probe_rtt_us":report.as_ref().map(|_| elapsed.as_micros()),
            "tv":report, "aligned":aligned,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::diagnostics::{DecoderSample, DisplaySample};

    #[test]
    fn trace_is_opt_in_rotates_and_stops_without_erasing_previous_data() {
        let dir = std::env::temp_dir().join(format!("qs-test-{:016x}", rand::random::<u64>()));
        fs::create_dir(&dir).unwrap();
        let flag = dir.join("performance.enabled");
        let log = dir.join("performance.jsonl");
        let previous = dir.join("performance.previous.jsonl");
        append(&dir, json!(1)).unwrap();
        assert!(!log.exists());
        fs::write(&flag, []).unwrap();
        append(&dir, json!(2)).unwrap();
        assert_eq!(fs::read(&log).unwrap(), b"2\n");
        let limit = 5 * 1024 * 1024;
        for n in [3, 4] {
            OpenOptions::new()
                .write(true)
                .open(&log)
                .unwrap()
                .set_len(limit)
                .unwrap();
            append(&dir, json!(n)).unwrap();
            assert_eq!(fs::metadata(&previous).unwrap().len(), limit);
        }
        fs::remove_file(flag).unwrap();
        append(&dir, json!(5)).unwrap();
        assert_eq!(fs::read(&log).unwrap(), b"4\n");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn align_only_fresh_matching_frames_and_require_a_render_callback_for_total() {
        let rec = Recorder::default();
        let t = Instant::now();
        let frame = Frame {
            frame_id: 11,
            pts_ms: 99,
            encoder: EncoderKind::Software,
            timing: FrameTiming {
                prepare_us: 100,
                encode_us: 1000,
                queue_us: 20,
                ..Default::default()
            },
            start: t,
            send_us: 33,
            bytes: 2048,
            keyframe: false,
            pace_us: 0,
            spacing_us: 0,
        };
        rec.record(frame);
        assert!(rec.recent().is_empty());
        rec.set_enabled(true);
        rec.record(frame);
        let mut report = ReceiverReport {
            decoder_age_us: 10000,
            decoder: DecoderSample {
                frame: Some(DisplaySample {
                    frame_id: 11,
                    pts_ms: 99,
                    age_us: 6000,
                    input_wait_us: 30,
                    decode_us: 2000,
                    callback_us: None,
                    surface_us: Some(100),
                }),
                ..Default::default()
            },
            ..Default::default()
        };
        let check = |r: &ReceiverReport| correlate(&rec.recent(), r, t + Duration::from_millis(20));
        let pair = check(&report).unwrap();
        assert_eq!(pair["send_to_tv_est_us"], 4000);
        assert_eq!(pair["prepare_to_surface_est_us"], 7250);
        let mut win = Window::new(Transmission::default());
        let mut k = frame;
        k.frame_id = 13;
        k.keyframe = true;
        rec.record(k);
        report.decoder.keyframe = report.decoder.frame.clone();
        report.decoder.keyframe.as_mut().unwrap().frame_id = 13;
        let mut row = || {
            win.row(
                &rec,
                TransportMode::Udp,
                Transmission::default(),
                Some(report.clone()),
                t + Duration::from_millis(20),
                Duration::ZERO,
            )
        };
        let first = row();
        assert_eq!(first["keyframe_aligned"]["sender"]["frame_id"], 13);
        assert_eq!(first["aligned"]["sender"]["frame_id"], 11);
        assert!(row()["keyframe_aligned"].is_null());
        report.decoder.frame.as_mut().unwrap().surface_us = None;
        assert!(check(&report).unwrap()["prepare_to_surface_est_us"].is_null());
        report.decoder.frame.as_mut().unwrap().pts_ms += 1;
        assert!(check(&report).is_none());
        report.decoder.frame.as_mut().unwrap().pts_ms = 99;
        report.decoder.frame.as_mut().unwrap().frame_id += 1;
        assert!(check(&report).is_none());
        report.decoder.frame.as_mut().unwrap().frame_id = 11;
        report.decoder_age_us = u64::MAX;
        assert!(check(&report).is_none());
        rec.set_enabled(false);
        assert!(rec.recent().is_empty());
    }
    #[test]
    fn late_large_frame_is_counted_in_completion_window_exactly_once() {
        assert_eq!(cpu_percent((100, 500), (120, 700)), Some(90.0));
        assert_eq!(cpu_percent((10, 10), (10, 10)), None);
        let mut w = Window::new(Transmission::default());
        let t = w.origin;
        let rec = Recorder::default();
        rec.set_enabled(true);
        rec.record(Frame {
            frame_id: 7,
            pts_ms: 33,
            encoder: EncoderKind::Software,
            timing: FrameTiming {
                capture_us: 450,
                readback_us: 720,
                convert_us: 5600,
                pipeline_wait_us: 87,
                target_kbps: 24000,
                burst_bytes: 1_000_000,
                pipeline_skips: 3,
                ..Default::default()
            },
            start: t,
            send_us: 1_795_000,
            bytes: 2400000,
            keyframe: true,
            pace_us: 1540000,
            spacing_us: 0,
        });
        for i in 1..=3 {
            let row = w.row(
                &rec,
                TransportMode::Udp,
                Default::default(),
                None,
                t + Duration::from_secs(i),
                Duration::ZERO,
            );
            assert_eq!(row["frames"], u64::from(i == 2));
            if i == 2 {
                assert_eq!(row["keyframe_max_bytes"], 2400000);
                assert_eq!(row["keyframe_bytes"], 2400000);
                assert_eq!(row["keyframe_send_us"]["max"], 1_795_000);
                assert_eq!(row["readback_us"]["median"], 720);
                assert_eq!(row["capture_us"]["max"], 450);
                assert!(row["scale_us"].is_null());
                assert_eq!(row["convert_us"]["p95"], 5600);
                assert_eq!(row["pipeline_wait_us"]["max"], 87);
                assert_eq!(row["latest"]["timing"]["pipeline_skips"], 3);
                assert_eq!(row["udp_pace_us"]["max"], 1540000);
            }
        }
    }
}
