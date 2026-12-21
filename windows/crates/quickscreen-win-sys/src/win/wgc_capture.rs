//! Native Windows Graphics Capture (WGC) + Direct3D 11 screen/window capture pipeline
//! with automatic, seamless GDI `StretchBlt` / `PrintWindow` fallback for virtual GPUs,
//! HDR surfaces, and Windows 11 ARM64 Prism x64-emulation environments.
//!
//! Primary path: `D3D11CreateDevice(D3D11_CREATE_DEVICE_BGRA_SUPPORT)`,
//! `CreateDirect3D11DeviceFromDXGIDevice`, `IGraphicsCaptureItemInterop`
//! (`CreateForMonitor` & `CreateForWindow`), `Direct3D11CaptureFramePool::CreateFreeThreaded`,
//! and `GraphicsCaptureSession`.
//!
//! Automatic fallback path: if WGC fails initialization, produces 0 mapped frames within 300ms,
//! hits a D3D11/WinRT surface interop error, or encounters a non-BGRA8 pixel format, the worker
//! switches live to `GdiCapturer` (`StretchBlt` for monitors, `PrintWindow(..., PW_RENDERFULLCONTENT)`
//! + `BitBlt` fallback for windows) feeding macroblock-aligned NV12 frames into
//! [`crate::win::mf_encoder::MfVideoEncoder`] stamped on `SessionMediaClock`.

use std::io::Write;
use std::mem::size_of;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use quickscreen_win_kit::{
    CaptureBackendError, CaptureTarget, ScreenCaptureBackend, SessionMediaClock,
    VideoCaptureConfig, VideoFrameCallback,
};
use windows::core::{factory, Interface};
use windows::Foundation::TypedEventHandler;
use windows::Graphics::Capture::{Direct3D11CaptureFramePool, GraphicsCaptureItem};
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP};
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D, D3D11_CPU_ACCESS_READ,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE, D3D11_MAP_READ, D3D11_SDK_VERSION,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
};
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_B8G8R8A8_UNORM_SRGB,
};
use windows::Win32::Graphics::Dxgi::IDXGIDevice;
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GetDC, GetMonitorInfoW,
    GetWindowDC, ReleaseDC, SelectObject, SetStretchBltMode, StretchBlt, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, COLORONCOLOR, DIB_RGB_COLORS, HBITMAP, HDC, HGDIOBJ,
    HMONITOR, MONITORINFO, SRCCOPY,
};
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::System::WinRT::Direct3D11::{
    CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED};
use windows::Win32::UI::WindowsAndMessaging::{GetWindowRect, IsWindow};

use crate::load_control::{SoftwareLoad, LatestInput};
use crate::nal_annexb::{bgra_to_nv12_into, fit_macroblock_dimensions, scale_bgra_bilinear_into};
use crate::win::display_enum::WinDisplayEnumerator;
use crate::win::mf_encoder::MfVideoEncoder;
use quickscreen_win_kit::{MediaSendQueue, VideoRateReadback};

/// `PW_RENDERFULLCONTENT` (Windows 8.1+) captures DWM/DirectComposition window contents cleanly.
const PW_RENDERFULLCONTENT: PRINT_WINDOW_FLAGS = PRINT_WINDOW_FLAGS(2);

/// Native Windows WGC (+ automatic GDI fallback) + Media Foundation `ScreenCaptureBackend`.
pub struct WinScreenCaptureBackend {
    video_rate: Arc<Mutex<Option<VideoRateReadback>>>,
    clock: SessionMediaClock,
    running: Arc<AtomicBool>,
    force_keyframe: Arc<AtomicBool>,
    target_bitrate_kbps: Arc<AtomicU32>,
    bitrate_dirty: Arc<AtomicBool>,
    fixed_fps: Arc<AtomicU32>,
    auto_reduce_resolution: Arc<AtomicBool>,
    worker: Mutex<Option<JoinHandle<()>>>,
    queue: Mutex<std::sync::Weak<MediaSendQueue>>,
}

impl WinScreenCaptureBackend {
    pub fn new(clock: SessionMediaClock) -> Self {
        Self {
            video_rate: Arc::default(),
            clock,
            running: Arc::new(AtomicBool::new(false)),
            force_keyframe: Arc::new(AtomicBool::new(true)),
            target_bitrate_kbps: Arc::new(AtomicU32::new(16_000)),
            bitrate_dirty: Arc::new(AtomicBool::new(false)),
            fixed_fps: Arc::new(AtomicU32::new(0)),
            auto_reduce_resolution: Arc::new(AtomicBool::new(false)),
            worker: Mutex::new(None),
            queue: Mutex::default(),
        }
    }
}

#[async_trait]
impl ScreenCaptureBackend for WinScreenCaptureBackend {
    fn video_rate_readback(&self) -> Option<VideoRateReadback> {
        *self.video_rate.lock().unwrap()
    }

    fn set_fixed_fps(&self, fps: u32) {
        self.fixed_fps.store(fps, Ordering::Relaxed);
    }

    fn set_auto_reduce_resolution(&self, enabled: bool) {
        self.auto_reduce_resolution
            .store(enabled, Ordering::Relaxed);
    }

    fn bind_send_queue(&self, queue: std::sync::Weak<MediaSendQueue>) {
        *self.queue.lock().unwrap() = queue;
    }

    fn supports_hardware_hevc(&self, width: u32, height: u32, fps: u32) -> bool {
        if unsafe { RoInitialize(RO_INIT_MULTITHREADED) }.is_err() {
            return false;
        }
        let available = MfVideoEncoder::probe_hardware_hevc(width, height, fps);
        unsafe { RoUninitialize() };
        available
    }

    async fn start_capture(
        &self,
        target: CaptureTarget,
        config: VideoCaptureConfig,
        on_frame: VideoFrameCallback,
    ) -> Result<(), CaptureBackendError> {
        self.stop_capture().await;

        // Pre-validate capture target before spawning the capture worker thread.
        let resolved_target = match target {
            CaptureTarget::Display {
                id,
                preserves_aspect_ratio,
                require_secondary,
            } => {
                let mon = WinDisplayEnumerator::find_monitor_by_id(id).ok_or_else(|| {
                    CaptureBackendError::TargetUnavailable(format!(
                        "找不到显示器 ID {id} 对应的 HMONITOR"
                    ))
                })?;
                // GDI names can be reused during a guest display reset.
                if require_secondary && mon.info.is_main {
                    return Err(CaptureBackendError::TargetUnavailable(
                        "副屏已变为主屏，已取消捕获。".into(),
                    ));
                }
                ResolvedTarget::Monitor {
                    hmonitor_raw: mon.hmonitor_raw,
                    preserves_aspect_ratio,
                }
            }
            CaptureTarget::Window { id, on_closed } => {
                let hwnd = HWND(id as usize as *mut core::ffi::c_void);
                let alive = unsafe { IsWindow(Some(hwnd)).as_bool() };
                if !alive {
                    return Err(CaptureBackendError::TargetUnavailable(format!(
                        "目标应用窗口 (0x{id:X}) 已关闭或无效"
                    )));
                }
                ResolvedTarget::Window {
                    hwnd_raw: id as usize as isize,
                    on_closed,
                }
            }
        };

        self.target_bitrate_kbps
            .store(config.bitrate_kbps.max(500), Ordering::Relaxed);
        self.bitrate_dirty.store(false, Ordering::SeqCst);
        self.force_keyframe.store(true, Ordering::SeqCst);
        self.running.store(true, Ordering::SeqCst);

        let running = self.running.clone();
        let force_keyframe = self.force_keyframe.clone();
        let target_bitrate_kbps = self.target_bitrate_kbps.clone();
        let video_rate = self.video_rate.clone();
        *video_rate.lock().unwrap() = None;
        let bitrate_dirty = self.bitrate_dirty.clone();
        let fixed_fps = self.fixed_fps.clone();
        let auto_reduce_resolution = self.auto_reduce_resolution.clone();
        let clock = self.clock.clone();
        let queue = self.queue.lock().unwrap().clone();

        let (init_tx, init_rx) = std::sync::mpsc::channel::<Result<(), CaptureBackendError>>();

        let init_tx_panic = init_tx.clone();
        let handle = std::thread::Builder::new()
            .name("quickscreen-win-capture".to_string())
            .spawn(move || {
                let panic_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    run_capture_worker(
                        resolved_target,
                        config,
                        clock,
                        on_frame,
                        running,
                        force_keyframe,
                        target_bitrate_kbps,
                        video_rate,
                        bitrate_dirty,
                        fixed_fps,
                        auto_reduce_resolution,
                        queue,
                        init_tx,
                    );
                }));
                if let Err(payload) = panic_res {
                    let msg = if let Some(s) = payload.downcast_ref::<&str>() {
                        (*s).to_string()
                    } else if let Some(s) = payload.downcast_ref::<String>() {
                        s.clone()
                    } else {
                        "unknown panic payload".to_string()
                    };
                    append_capture_log(&format!("FATAL worker panic caught: {msg}"));
                    let _ = init_tx_panic.send(Err(CaptureBackendError::InitializationFailed(
                        format!("capture worker panicked: {msg}"),
                    )));
                }
            })
            .map_err(|e| {
                CaptureBackendError::InitializationFailed(format!("spawn capture worker: {e}"))
            })?;

        let init_result = tokio::task::spawn_blocking(move || {
            init_rx
                .recv_timeout(Duration::from_secs(5))
                .unwrap_or_else(|_| {
                    Err(CaptureBackendError::InitializationFailed(
                        "Windows capture worker initialization timed out".to_string(),
                    ))
                })
        })
        .await
        .map_err(|e| CaptureBackendError::InitializationFailed(format!("join init: {e}")))?;

        match init_result {
            Ok(()) => {
                *self.worker.lock().unwrap() = Some(handle);
                Ok(())
            }
            Err(err) => {
                self.running.store(false, Ordering::SeqCst);
                let _ = handle.join();
                Err(err)
            }
        }
    }

    fn update_encoding_quality(&self, bitrate_kbps: u32, _quality: f32) {
        self.target_bitrate_kbps
            .store(bitrate_kbps.max(500), Ordering::Relaxed);
        self.bitrate_dirty.store(true, Ordering::SeqCst);
    }

    fn request_key_frame(&self) {
        self.force_keyframe.store(true, Ordering::SeqCst);
    }

    async fn stop_capture(&self) {
        self.running.store(false, Ordering::SeqCst);
        let handle = self.worker.lock().unwrap().take();
        if let Some(handle) = handle {
            let _ = tokio::task::spawn_blocking(move || {
                let _ = handle.join();
            })
            .await;
        }
    }
}

enum ResolvedTarget {
    Monitor {
        hmonitor_raw: isize,
        preserves_aspect_ratio: bool,
    },
    Window {
        hwnd_raw: isize,
        on_closed: Arc<dyn Fn() + Send + Sync>,
    },
}

struct ActiveWgcState {
    d3d_device: ID3D11Device,
    d3d_ctx: ID3D11DeviceContext,
    winrt_device: IDirect3DDevice,
    _item: GraphicsCaptureItem,
    frame_pool: Direct3D11CaptureFramePool,
    session: windows::Graphics::Capture::GraphicsCaptureSession,
    closed_flag: Arc<AtomicBool>,
    frame_arrived_flag: Arc<AtomicBool>,
    replacement: Option<windows::Graphics::Capture::Direct3D11CaptureFrame>,
    staging_tex: Option<(ID3D11Texture2D, u32, u32)>,
    last_pool_size: windows::Graphics::SizeInt32,
    started_at: Instant,
}

impl ActiveWgcState {
    fn close(self) {
        let _ = self.session.Close();
        let _ = self.frame_pool.Close();
    }
}

#[allow(clippy::too_many_arguments)]
fn run_capture_worker(
    target: ResolvedTarget,
    config: VideoCaptureConfig,
    clock: SessionMediaClock,
    on_frame: VideoFrameCallback,
    running: Arc<AtomicBool>,
    force_keyframe: Arc<AtomicBool>,
    target_bitrate_kbps: Arc<AtomicU32>,
    video_rate: Arc<Mutex<Option<VideoRateReadback>>>,
    bitrate_dirty: Arc<AtomicBool>,
    fixed_fps: Arc<AtomicU32>,
    auto_reduce_resolution: Arc<AtomicBool>,
    queue: std::sync::Weak<MediaSendQueue>,
    init_tx: std::sync::mpsc::Sender<Result<(), CaptureBackendError>>,
) {
    let ro_inited = unsafe { RoInitialize(RO_INIT_MULTITHREADED).is_ok() };

    let preserves_aspect = match &target {
        ResolvedTarget::Monitor {
            preserves_aspect_ratio,
            ..
        } => *preserves_aspect_ratio,
        ResolvedTarget::Window { .. } => true,
    };

    let on_closed_cb: Option<Arc<dyn Fn() + Send + Sync>> = match &target {
        ResolvedTarget::Window { on_closed, .. } => Some(on_closed.clone()),
        ResolvedTarget::Monitor { .. } => None,
    };

    let target_hwnd = match &target {
        ResolvedTarget::Window { hwnd_raw, .. } => Some(HWND(*hwnd_raw as *mut core::ffi::c_void)),
        ResolvedTarget::Monitor { .. } => None,
    };

    // Try WGC first; if WGC setup fails, immediately start in GDI BitBlt/PrintWindow mode.
    let mut wgc_opt: Option<ActiveWgcState> = match setup_wgc_session(&target, &config) {
        Ok(state) => Some(state),
        Err(err) => {
            append_capture_log(&format!(
                "WGC initialization failed ({err}); starting directly with GDI BitBlt/PrintWindow fallback"
            ));
            None
        }
    };

    let (init_src_w, init_src_h) = if let Some(ref wgc) = wgc_opt {
        (
            wgc.last_pool_size.Width.max(2) as u32,
            wgc.last_pool_size.Height.max(2) as u32,
        )
    } else {
        query_target_dimensions(&target).unwrap_or((config.width, config.height))
    };

    let (init_enc_w, init_enc_h) = compute_encoded_size(
        init_src_w,
        init_src_h,
        config.width,
        config.height,
        preserves_aspect,
    );

    // Ensure the worker wakes even if capture unwinds before the join.
    struct CloseOnDrop(Arc<LatestInput<Prepared>>);
    impl Drop for CloseOnDrop {
        fn drop(&mut self) { self.0.close(); }
    }
    let jobs = Arc::new(LatestInput::<Prepared>::default());
    let close_jobs = CloseOnDrop(jobs.clone());
    let receiver = jobs.clone();
    let (feedback, replies) = std::sync::mpsc::channel::<Feedback>();
    let (ready, wait) = std::sync::mpsc::channel();
    // Encoder and its COM objects are created, used and destroyed in one MTA.
    // At most one picture waits while another is in the MFT. Transfer ownership
    // of the NV12 buffer and recycle the previous picture instead of copying 4K.
    let requested = config;
    let initial = requested.clone();
    let active = running.clone();
    let idr = force_keyframe.clone();
    let encoder_thread = std::thread::spawn(move || {
        let _runtime = EncoderRuntime(unsafe { RoInitialize(RO_INIT_MULTITHREADED).is_ok() });
        let encoder = match MfVideoEncoder::new(
            init_enc_w,
            init_enc_h,
            initial.fps,
            initial.codec,
            initial.bitrate_kbps,
        ) {
            Ok(e) => e,
            Err(e) => {
                let _ = ready.send(Err(e));
                return;
            }
        };
        if ready.send(Ok(!encoder.is_hardware())).is_err() {
            return;
        }
        encode_jobs(encoder, receiver, feedback, active, idr, on_frame, video_rate);
    });
    let init = wait.recv().unwrap_or_else(|_| {
        Err(CaptureBackendError::InitializationFailed(
            "encoder stopped during startup".into(),
        ))
    });
    if let Ok(mut software) = init {
        let _ = init_tx.send(Ok(()));
        let mut gdi = GdiCapturer::new();
        let mut scaled = Vec::new();
        let mut pool = vec![Vec::new(), Vec::new(), Vec::new()];
        let mut replaced = 0u64;
        let mut readback_replacements = 0u64;
        let mut load = SoftwareLoad::default();
        let mut config = requested.clone();
        let mut next_capture = Instant::now();
        let mut waiting_for_source = false;
        let mut last_submit = Instant::now();
        let mut submitted = 0u64;
        let mut cached = false;
        let mut outstanding = 0usize;
        let mut skips = 0u64;
        let mut failures = 0;
        let mut blocked = false;
        while running.load(Ordering::Acquire) && !encoder_thread.is_finished() {
            if wgc_opt
                .as_ref()
                .is_some_and(|w| w.closed_flag.load(Ordering::SeqCst))
                || target_hwnd.is_some_and(|h| unsafe { !IsWindow(Some(h)).as_bool() })
            {
                if let Some(cb) = &on_closed_cb {
                    cb();
                }
                break;
            }
            load.fixed_fps = fixed_fps.load(Ordering::Relaxed);
            let auto = auto_reduce_resolution.load(Ordering::Relaxed);
            let rate = target_bitrate_kbps.load(Ordering::Relaxed);
            let old_size = (config.width, config.height);
            while let Ok(reply) = replies.try_recv() {
                outstanding -= 1;
                if let Some(buffer) = reply.buffer {
                    pool.push(buffer);
                }
                software = reply.software;
                if reply.failed {
                    cached = false;
                }
                if software {
                    config = load.step(&requested, rate, auto, reply.work, reply.key_bytes);
                }
            }
            if software {
                config = load.step(&requested, rate, auto, 0, 0);
            } else if bitrate_dirty.swap(false, Ordering::AcqRel) {
                config.bitrate_kbps = rate;
            }
            let now = Instant::now();
            if old_size != (config.width, config.height) {
                cached = false;
                if let Some(wgc) = wgc_opt.as_mut() {
                    wgc.started_at = now;
                }
                force_keyframe.store(true, Ordering::Release);
            }
            if now < next_capture {
                std::thread::sleep((next_capture - now).min(Duration::from_millis(10)));
                continue;
            }
            if outstanding >= 3 || queue.upgrade().is_some_and(|q| q.video_backlogged()) {
                if !blocked {
                    skips += 1;
                    blocked = true;
                }
                std::thread::sleep(Duration::from_millis(2));
                continue;
            }
            blocked = false;
            let mut pixels = pool.pop().expect("three reusable planes");
            let mut timing = quickscreen_win_kit::FrameTiming {
                pipeline_skips: skips,
                ..Default::default()
            };
            let mut tag = "WGC";
            let mut fresh = false;
            if let Some(wgc) = wgc_opt.as_mut() {
                let mut fail = None;
                let replacing = wgc.replacement.is_some();
                if let Some(frame) = wgc.replacement.take().or_else(|| wgc.frame_pool.TryGetNextFrame().ok()) {
                    let frame = if let Ok(newer) = wgc.frame_pool.TryGetNextFrame() {
                        let _ = frame.Close();
                        newer
                    } else {
                        frame
                    };
                    let size = frame.ContentSize().unwrap_or(wgc.last_pool_size);
                    if size.Width > 0 && size.Height > 0 {
                        if size.Width != wgc.last_pool_size.Width
                            || size.Height != wgc.last_pool_size.Height
                        {
                            let _ = wgc.frame_pool.Recreate(
                                &wgc.winrt_device,
                                DirectXPixelFormat::B8G8R8A8UIntNormalized,
                                2,
                                size,
                            );
                            wgc.last_pool_size = size;
                        }
                        match extract_wgc_frame_to_nv12(
                            wgc,
                            &frame,
                            !cached || replacing,
                            size,
                            &config,
                            preserves_aspect,
                            &mut timing,
                            &mut scaled,
                            &mut pixels,
                        ) {
                            Ok(true) => fresh = true,
                            Ok(false) => {
                                // The newer WGC frame is held for the next iteration.
                                let _ = frame.Close();
                                readback_replacements += 1;
                                skips += 1;
                                pool.push(pixels);
                                continue;
                            }
                            Err(reason) => fail = Some(reason),
                        }
                    }
                    let _ = frame.Close();
                } else if !cached && wgc.started_at.elapsed() >= Duration::from_millis(300) {
                    fail = Some(format!(
                        "no WGC frame within 300ms (arrival={})",
                        wgc.frame_arrived_flag.load(Ordering::Acquire)
                    ));
                }
                if let Some(reason) = fail {
                    append_capture_log(&format!("Switching WGC to GDI: {reason}"));
                    if let Some(w) = wgc_opt.take() {
                        w.close();
                    }
                }
            }
            if wgc_opt.is_none() {
                tag = "GDI";
                match gdi.capture_to_nv12(
                    &target,
                    &config,
                    preserves_aspect,
                    &mut timing,
                    &mut scaled,
                    &mut pixels,
                ) {
                    Ok(()) => fresh = true,
                    Err(err) => {
                        if failures < 8 {
                            append_capture_log(&format!("GDI frame error: {err}"));
                        }
                        failures += 1;
                    }
                }
            }
            if fresh {
                cached = true;
                let stages = timing.readback_us + timing.scale_us + timing.convert_us;
                timing.capture_us = (now.elapsed().as_micros() as u64).saturating_sub(stages);
            } else {
                pool.push(pixels);
                let due = last_submit.elapsed()
                    >= Duration::from_millis(if submitted < 8 { 20 } else { 250 });
                if !cached || outstanding > 0 || (!due && !force_keyframe.load(Ordering::Acquire)) {
                    waiting_for_source = true;
                    std::thread::sleep(Duration::from_millis(if wgc_opt.is_some() {
                        2
                    } else {
                        16
                    }));
                    continue;
                }
                pixels = Vec::new();
                timing = quickscreen_win_kit::FrameTiming {
                    cached: 1,
                    pipeline_skips: skips,
                    ..Default::default()
                };
            }
            if software {
                load.apply_profile(&mut timing);
            }
            if fresh && !waiting_for_source {
                timing.scheduler_late_us = now.saturating_duration_since(next_capture).as_micros() as u64;
            }
            waiting_for_source = false;
            timing.replaced_inputs = replaced;
            timing.readback_replacements = readback_replacements;
            timing.fps = config.fps;
            let frame = Prepared {
                pixels,
                timing,
                config: config.clone(),
                start: now,
                ready: Instant::now(),
                pts_ms: clock.pts_ms(),
                tag,
            };
            if let Some(old) = jobs.replace(frame) {
                outstanding -= 1;
                if old.timing.cached == 0 { pool.push(old.pixels); }
                replaced += 1;
                skips += 1;
            }
            submitted += 1;
            outstanding += 1;
            last_submit = now;
            next_capture = now + crate::load_control::next_delay(
                config.fps, now.saturating_duration_since(next_capture),
            );
        }
    } else {
        let _ = init_tx.send(init.map(|_| ()));
    }
    drop(close_jobs);
    if encoder_thread.join().is_err() {
        append_capture_log("encoder thread terminated unexpectedly");
        running.store(false, Ordering::Release);
        if let Some(cb) = &on_closed_cb {
            cb();
        }
    }
    if let Some(wgc) = wgc_opt.take() {
        wgc.close();
    }
    if ro_inited {
        unsafe { RoUninitialize() };
    }
}

fn encode_jobs(
    mut encoder: MfVideoEncoder,
    receiver: Arc<LatestInput<Prepared>>,
    feedback: std::sync::mpsc::Sender<Feedback>,
    active: Arc<AtomicBool>,
    idr: Arc<AtomicBool>,
    on_frame: VideoFrameCallback,
    video_rate: Arc<Mutex<Option<VideoRateReadback>>>,
) {
    let mut last_controls = None;
    let mut last = Vec::new();
    let mut pending = std::collections::VecDeque::new();
    let mut distance = 0u32;
    let mut emitted = 0;
    let mut errors = 0;
    let mut rate = encoder.bitrate_kbps();
    while let Some(mut job) = receiver.take() {
        if !active.load(Ordering::Acquire) {
            break;
        }
        let cached = job.timing.cached != 0;
        let mut returned = None;
        let mut work = 0;
        let mut key_bytes = 0;
        if !cached {
            let dims = (job.timing.width, job.timing.height);
            if encoder.dimensions() != dims {
                if let Err(reason) =
                    ensure_encoder_dimensions(&mut encoder, dims.0, dims.1, &job.config)
                {
                    append_capture_log(&reason);
                    // Never pass a resized plane to the old transform.
                    if feedback
                        .send(Feedback {
                            software: !encoder.is_hardware(),
                            work,
                            key_bytes,
                            buffer: Some(job.pixels),
                            failed: true,
                        })
                        .is_err()
                    {
                        break;
                    }
                    continue;
                }
                rate = job.config.bitrate_kbps;
                pending.clear();
                idr.store(true, Ordering::Release);
            }
            returned = Some(std::mem::replace(&mut last, job.pixels));
        }
        if rate != job.config.bitrate_kbps {
            rate = job.config.bitrate_kbps;
            encoder.update_bitrate(rate);
        }
        if !last.is_empty() {
            let start = Instant::now();
            let prep = job.ready.duration_since(job.start);
            job.timing.pipeline_wait_us = start.duration_since(job.ready).as_micros() as u64;
            job.timing.prepare_us = start.duration_since(job.start).as_micros() as u64;
            // Keep the negotiated media type. Only submission cadence and
            // sample duration change, so a rate change never forces an IDR.
            encoder.set_sample_fps(job.config.fps);
            job.timing.fps = job.config.fps;
            job.timing.target_kbps = rate;
            if !encoder.is_hardware() {
                job.timing.burst_bytes = quickscreen_win_kit::burst_budget(rate);
                encoder.apply_software_controls(&mut job.timing);
            }
            // Query COM only on the encoder's MTA and only on actual control changes.
            let controls = (encoder.dimensions(), rate, job.timing.gop_frames, job.timing.min_qp);
            if last_controls != Some(controls) {
                let observed = encoder.video_rate_readback();
                *video_rate.lock().unwrap() = observed;
                last_controls = Some(controls);
            }
            key_bytes = encode_and_emit_frame(
                &mut encoder,
                &last,
                job.pts_ms,
                &idr,
                &on_frame,
                &mut distance,
                &mut emitted,
                &mut errors,
                job.timing,
                &mut pending,
                job.tag,
            );
            if !cached {
                work = prep.max(start.elapsed()).as_micros() as u64;
            }
        }
        if feedback
            .send(Feedback {
                software: !encoder.is_hardware(),
                work,
                key_bytes,
                buffer: returned,
                failed: false,
            })
            .is_err()
        {
            break;
        }
    }
}

struct EncoderRuntime(bool);
impl Drop for EncoderRuntime {
    fn drop(&mut self) {
        if self.0 {
            unsafe { RoUninitialize() };
        }
    }
}

struct Prepared {
    pixels: Vec<u8>,
    timing: quickscreen_win_kit::FrameTiming,
    config: VideoCaptureConfig,
    start: Instant,
    ready: Instant,
    pts_ms: u32,
    tag: &'static str,
}

struct Feedback {
    software: bool,
    work: u64,
    key_bytes: u32,
    buffer: Option<Vec<u8>>,
    failed: bool,
}

#[allow(clippy::too_many_arguments)]
fn extract_wgc_frame_to_nv12(
    wgc: &mut ActiveWgcState,
    frame: &windows::Graphics::Capture::Direct3D11CaptureFrame,
    must_finish: bool,
    content_size: windows::Graphics::SizeInt32,
    config: &VideoCaptureConfig,
    preserves_aspect: bool,
    timing: &mut quickscreen_win_kit::FrameTiming,
    scaled_bgra_buf: &mut Vec<u8>,
    nv12_buf: &mut Vec<u8>,
) -> Result<bool, String> {
    let surface = frame
        .Surface()
        .map_err(|e| format!("frame.Surface() failed: {e}"))?;
    let access: IDirect3DDxgiInterfaceAccess = surface
        .cast()
        .map_err(|e| format!("cast IDirect3DDxgiInterfaceAccess failed: {e}"))?;
    let src_tex: ID3D11Texture2D = unsafe { access.GetInterface() }
        .map_err(|e| format!("GetInterface<ID3D11Texture2D> failed: {e}"))?;

    let mut desc = D3D11_TEXTURE2D_DESC::default();
    unsafe { src_tex.GetDesc(&mut desc) };

    if !is_bgra8_format(desc.Format) {
        return Err(format!(
            "unsupported WGC DXGI_FORMAT {:?} (non-BGRA8/HDR surface)",
            desc.Format
        ));
    }

    if desc.Width < 2 || desc.Height < 2 || content_size.Width < 2 || content_size.Height < 2 {
        return Err("WGC frame has no usable content".into());
    }
    let src_w = (content_size.Width as u32).min(desc.Width);
    let src_h = (content_size.Height as u32).min(desc.Height);

    let need_new_staging = match &wgc.staging_tex {
        Some((_, sw, sh)) => *sw != desc.Width || *sh != desc.Height,
        None => true,
    };
    if need_new_staging {
        let new_staging =
            create_staging_texture(&wgc.d3d_device, desc.Width, desc.Height, desc.Format)
                .map_err(|e| format!("create_staging_texture failed: {e}"))?;
        wgc.staging_tex = Some((new_staging, desc.Width, desc.Height));
    }

    let Some((ref staging, _, _)) = wgc.staging_tex else {
        return Err("staging texture missing".to_string());
    };

    let (enc_w, enc_h) =
        compute_encoded_size(src_w, src_h, config.width, config.height, preserves_aspect);
    (timing.width, timing.height) = (enc_w, enc_h);

    unsafe {
        let readback = Instant::now();
        if src_w < desc.Width || src_h < desc.Height {
            // WGC can retain the old, larger pool texture while a window shrinks.
            // Only move the valid content rectangle to CPU-readable memory.
            let area = windows::Win32::Graphics::Direct3D11::D3D11_BOX {
                left: 0, top: 0, front: 0, right: src_w, bottom: src_h, back: 1,
            };
            wgc.d3d_ctx.CopySubresourceRegion(staging, 0, 0, 0, 0, &src_tex, 0, Some(&area));
        } else {
            wgc.d3d_ctx.CopyResource(staging, &src_tex);
        }
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        use windows::Win32::Graphics::Direct3D11::D3D11_MAP_FLAG_DO_NOT_WAIT;
        use windows::Win32::Graphics::Dxgi::DXGI_ERROR_WAS_STILL_DRAWING;
        let mut poll = !must_finish && (enc_w.max(enc_h) > 1920 || enc_w.min(enc_h) > 1080);
        if poll {
            wgc.d3d_ctx.Flush();
        }
        loop {
            let flags = if poll { D3D11_MAP_FLAG_DO_NOT_WAIT.0 as u32 } else { 0 };
            match wgc.d3d_ctx.Map(staging, 0, D3D11_MAP_READ, flags, Some(&mut mapped)) {
                Ok(()) => break,
                Err(e) if poll && e.code() == DXGI_ERROR_WAS_STILL_DRAWING => {
                    if crate::load_control::may_replace_readback(config.fps, readback.elapsed(), must_finish) {
                        if let Ok(newer) = wgc.frame_pool.TryGetNextFrame() {
                            wgc.replacement = Some(newer);
                            return Ok(false);
                        }
                        // Never lose the final change on a now-static desktop.
                        poll = false;
                    } else {
                        std::thread::sleep(Duration::from_millis(1));
                    }
                }
                Err(_) if poll => poll = false, // Driver lacks nonblocking map.
                Err(e) => return Err(format!("ID3D11DeviceContext::Map failed: {e}")),
            }
        }

        timing.readback_us = readback.elapsed().as_micros() as u64;
        let stride = mapped.RowPitch as usize;
        let total_bytes = stride * (src_h as usize);
        if mapped.pData.is_null() || stride < (src_w as usize) * 4 {
            wgc.d3d_ctx.Unmap(staging, 0);
            return Err("Map returned null pData or invalid RowPitch".to_string());
        }
        let raw_bgra = std::slice::from_raw_parts(mapped.pData as *const u8, total_bytes);

        let (target_w, target_h) = (enc_w, enc_h);
        if src_w == target_w && src_h == target_h {
            let convert = Instant::now();
            bgra_to_nv12_into(
                raw_bgra,
                target_w as usize,
                target_h as usize,
                stride,
                nv12_buf,
            );
            timing.convert_us = convert.elapsed().as_micros() as u64;
        } else {
            let scale = Instant::now();
            scale_bgra_bilinear_into(
                raw_bgra,
                src_w as usize,
                src_h as usize,
                stride,
                target_w as usize,
                target_h as usize,
                scaled_bgra_buf,
            );
            timing.scale_us = scale.elapsed().as_micros() as u64;
            let convert = Instant::now();
            bgra_to_nv12_into(
                scaled_bgra_buf,
                target_w as usize,
                target_h as usize,
                (target_w as usize) * 4,
                nv12_buf,
            );
            timing.convert_us = convert.elapsed().as_micros() as u64;
        }

        wgc.d3d_ctx.Unmap(staging, 0);
    }

    Ok(true)
}

fn thread_cpu_us() -> Option<u64> {
    use windows::Win32::Foundation::FILETIME;
    use windows::Win32::System::Threading::{GetCurrentThread, GetThreadTimes};
    let mut created = FILETIME::default();
    let mut exited = FILETIME::default();
    let mut kernel = FILETIME::default();
    let mut user = FILETIME::default();
    unsafe { GetThreadTimes(GetCurrentThread(), &mut created, &mut exited, &mut kernel, &mut user).ok()?; }
    let ticks = |v: FILETIME| ((v.dwHighDateTime as u64) << 32) | v.dwLowDateTime as u64;
    Some((ticks(kernel) + ticks(user)) / 10)
}

#[allow(clippy::too_many_arguments)]
fn encode_and_emit_frame(
    encoder: &mut MfVideoEncoder,
    nv12_buf: &[u8],
    pts_ms: u32,
    force_keyframe: &AtomicBool,
    on_frame: &VideoFrameCallback,
    distance: &mut u32,
    emitted_video_frames: &mut u64,
    encode_error_count: &mut u32,
    mut timing: quickscreen_win_kit::FrameTiming,
    pending: &mut std::collections::VecDeque<(u32, Instant, quickscreen_win_kit::FrameTiming)>,
    tag: &str,
) -> u32 {
    let mut key_bytes = 0;
    let forced = force_keyframe.swap(false, Ordering::SeqCst);
    timing.refresh_request = if *emitted_video_frames == 0 {
        1
    } else if forced {
        2
    } else if !encoder.is_hardware() && quickscreen_win_kit::qs_video_refresh_due(*distance, timing.gop_frames) {
        3
    } else { 0 };
    if timing.refresh_request != 0 {
        encoder.request_key_frame();
    }

    let started = Instant::now();
    if pending.len() >= 128 {
        pending.pop_front();
    }
    pending.push_back((pts_ms, started, timing));
    let cpu_start = thread_cpu_us();
    match encoder.encode_nv12(nv12_buf, pts_ms) {
        Ok(encoded_frames) => {
            let last_encode_time = Instant::now();
            if let Some((_, _, input)) = pending.back_mut() {
                input.encode_thread_cpu_us = cpu_start.zip(thread_cpu_us())
                    .and_then(|(start,end)| end.checked_sub(start));
            }
            for mut ef in encoded_frames {
                // MFTs reset their own counters on size changes and hardware fallback.
                ef.frame_id = *emitted_video_frames as u32;
                ef.encoded_at = Some(last_encode_time);
                (ef.timing.width, ef.timing.height) = encoder.dimensions();
                ef.timing.fps = encoder.fps();
                ef.timing.codec = match ef.codec {
                    quickscreen_win_kit::VideoCodec::H264 => 264,
                    quickscreen_win_kit::VideoCodec::H265 => 265,
                };
                if let Some(idx) = pending.iter().position(|t| t.0 == ef.pts_ms) {
                    let (_, start, mut profile) = pending[idx];
                    profile.width = ef.timing.width;
                    profile.height = ef.timing.height;
                    profile.codec = ef.timing.codec;
                    if profile.fps == 0 { profile.fps = ef.timing.fps; }
                    profile.encode_us = last_encode_time.duration_since(start).as_micros() as u64;
                    ef.timing = profile;
                    if !ef.is_codec_config {
                        pending.remove(idx);
                    }
                }
                if !ef.is_codec_config {
                    *distance = if ef.is_keyframe { 1 } else { distance.saturating_add(1) };
                }
                if ef.is_keyframe && !ef.is_codec_config {
                    key_bytes = ef.annex_b_data.len() as u32;
                }
                if *emitted_video_frames == 0 {
                    append_capture_log(&format!(
                        "First encoded frame emitted ({tag}, {}): csd={} key={} bytes={}",
                        encoder.input_layout_summary(),
                        ef.is_codec_config,
                        ef.is_keyframe,
                        ef.annex_b_data.len()
                    ));
                }
                *emitted_video_frames += 1;
                on_frame(ef);
            }
        }
        Err(err) => {
            if *encode_error_count < 8 {
                append_capture_log(&format!("encode_nv12({tag}) error: {err}"));
            }
            *encode_error_count = encode_error_count.saturating_add(1);
        }
    }
    key_bytes
}

fn ensure_encoder_dimensions(
    encoder: &mut MfVideoEncoder,
    enc_w: u32,
    enc_h: u32,
    config: &VideoCaptureConfig,
) -> Result<(), String> {
    if encoder.dimensions() != (enc_w, enc_h) {
        let create = if encoder.is_hardware() {
            MfVideoEncoder::new
        } else {
            MfVideoEncoder::new_software_sync
        };
        let replacement = create(enc_w, enc_h, config.fps, config.codec, config.bitrate_kbps)
            .map_err(|_| "unable to reconfigure video encoder".to_owned())?;
        replacement.request_key_frame();
        *encoder = replacement;
    }
    Ok(())
}

fn is_bgra8_format(fmt: DXGI_FORMAT) -> bool {
    fmt == DXGI_FORMAT_B8G8R8A8_UNORM || fmt == DXGI_FORMAT_B8G8R8A8_UNORM_SRGB
}

fn query_target_dimensions(target: &ResolvedTarget) -> Option<(u32, u32)> {
    match target {
        ResolvedTarget::Monitor { hmonitor_raw, .. } => {
            let hmon = HMONITOR(*hmonitor_raw as *mut core::ffi::c_void);
            let mut mi = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if unsafe { GetMonitorInfoW(hmon, &mut mi).as_bool() } {
                let w = (mi.rcMonitor.right - mi.rcMonitor.left).max(2) as u32;
                let h = (mi.rcMonitor.bottom - mi.rcMonitor.top).max(2) as u32;
                Some((w, h))
            } else {
                None
            }
        }
        ResolvedTarget::Window { hwnd_raw, .. } => {
            let hwnd = HWND(*hwnd_raw as *mut core::ffi::c_void);
            let mut rect = RECT::default();
            if unsafe { GetWindowRect(hwnd, &mut rect).is_ok() } {
                let w = (rect.right - rect.left).max(2) as u32;
                let h = (rect.bottom - rect.top).max(2) as u32;
                Some((w, h))
            } else {
                None
            }
        }
    }
}

/// Reusable Win32 GDI top-down 32-bit BGRA DIB surface for universal screen/window fallback.
struct GdiSurface {
    mem_dc: HDC,
    bitmap: HBITMAP,
    old_obj: HGDIOBJ,
    bits: *mut u8,
    width: u32,
    height: u32,
}

impl GdiSurface {
    fn create(reference_dc: HDC, width: u32, height: u32) -> Result<Self, String> {
        unsafe {
            let mem_dc = CreateCompatibleDC(Some(reference_dc));
            if mem_dc.is_invalid() {
                return Err("CreateCompatibleDC failed".to_string());
            }

            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width as i32,
                    // Negative height selects top-down DIB ordering matching BGRA row layout.
                    biHeight: -(height as i32),
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };

            let mut bits_ptr: *mut core::ffi::c_void = std::ptr::null_mut();
            let bitmap =
                CreateDIBSection(Some(mem_dc), &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0)
                    .map_err(|e| {
                        let _ = DeleteDC(mem_dc);
                        format!("CreateDIBSection({width}x{height}) failed: {e}")
                    })?;

            if bitmap.is_invalid() || bits_ptr.is_null() {
                let _ = DeleteDC(mem_dc);
                return Err("CreateDIBSection returned null pixel buffer".to_string());
            }

            let old_obj = SelectObject(mem_dc, HGDIOBJ(bitmap.0));
            let _ = SetStretchBltMode(mem_dc, COLORONCOLOR);

            Ok(Self {
                mem_dc,
                bitmap,
                old_obj,
                bits: bits_ptr as *mut u8,
                width,
                height,
            })
        }
    }

    fn as_bgra_slice(&self) -> &[u8] {
        let len = (self.width as usize) * (self.height as usize) * 4;
        unsafe { std::slice::from_raw_parts(self.bits, len) }
    }
}

impl Drop for GdiSurface {
    fn drop(&mut self) {
        unsafe {
            if !self.mem_dc.is_invalid() {
                if !self.old_obj.is_invalid() {
                    let _ = SelectObject(self.mem_dc, self.old_obj);
                }
                if !self.bitmap.is_invalid() {
                    let _ = DeleteObject(HGDIOBJ(self.bitmap.0));
                }
                let _ = DeleteDC(self.mem_dc);
            }
        }
    }
}

struct GdiCapturer {
    surface: Option<GdiSurface>,
}

impl GdiCapturer {
    fn new() -> Self {
        Self { surface: None }
    }

    fn ensure_surface(
        &mut self,
        ref_dc: HDC,
        width: u32,
        height: u32,
    ) -> Result<&GdiSurface, String> {
        let needs_recreate = match &self.surface {
            Some(s) => s.width != width || s.height != height,
            None => true,
        };
        if needs_recreate {
            self.surface = None;
            self.surface = Some(GdiSurface::create(ref_dc, width, height)?);
        }
        self.surface
            .as_ref()
            .ok_or_else(|| "GDI surface missing".to_string())
    }

    #[allow(clippy::too_many_arguments)]
    fn capture_to_nv12(
        &mut self,
        target: &ResolvedTarget,
        config: &VideoCaptureConfig,
        preserves_aspect: bool,
        timing: &mut quickscreen_win_kit::FrameTiming,
        scaled_bgra_buf: &mut Vec<u8>,
        nv12_buf: &mut Vec<u8>,
    ) -> Result<(), String> {
        match target {
            ResolvedTarget::Monitor { hmonitor_raw, .. } => {
                let hmon = HMONITOR(*hmonitor_raw as *mut core::ffi::c_void);
                let mut mi = MONITORINFO {
                    cbSize: size_of::<MONITORINFO>() as u32,
                    ..Default::default()
                };
                if !unsafe { GetMonitorInfoW(hmon, &mut mi).as_bool() } {
                    return Err("GetMonitorInfoW failed".to_string());
                }

                let mon_x = mi.rcMonitor.left;
                let mon_y = mi.rcMonitor.top;
                let mon_w = (mi.rcMonitor.right - mi.rcMonitor.left).max(2) as u32;
                let mon_h = (mi.rcMonitor.bottom - mi.rcMonitor.top).max(2) as u32;

                let (enc_w, enc_h) = compute_encoded_size(
                    mon_w,
                    mon_h,
                    config.width,
                    config.height,
                    preserves_aspect,
                );
                (timing.width, timing.height) = (enc_w, enc_h);
                let (target_w, target_h) = (enc_w, enc_h);

                unsafe {
                    let screen_dc = GetDC(None);
                    if screen_dc.is_invalid() {
                        return Err("GetDC(NULL) failed".to_string());
                    }

                    let surf_res = self.ensure_surface(screen_dc, target_w, target_h);
                    let Ok(surface) = surf_res else {
                        let _ = ReleaseDC(None, screen_dc);
                        return Err(surf_res
                            .err()
                            .unwrap_or_else(|| "GDI surface error".to_string()));
                    };

                    let rop = windows::Win32::Graphics::Gdi::ROP_CODE(SRCCOPY.0 | CAPTUREBLT.0);
                    let blt_ok = if mon_w == target_w && mon_h == target_h {
                        BitBlt(
                            surface.mem_dc,
                            0,
                            0,
                            target_w as i32,
                            target_h as i32,
                            Some(screen_dc),
                            mon_x,
                            mon_y,
                            rop,
                        )
                        .is_ok()
                    } else {
                        StretchBlt(
                            surface.mem_dc,
                            0,
                            0,
                            target_w as i32,
                            target_h as i32,
                            Some(screen_dc),
                            mon_x,
                            mon_y,
                            mon_w as i32,
                            mon_h as i32,
                            rop,
                        )
                        .as_bool()
                    };

                    let _ = ReleaseDC(None, screen_dc);
                    if !blt_ok {
                        return Err("GDI BitBlt/StretchBlt returned false".to_string());
                    }

                    let convert = Instant::now();
                    bgra_to_nv12_into(
                        surface.as_bgra_slice(),
                        target_w as usize,
                        target_h as usize,
                        (target_w as usize) * 4,
                        nv12_buf,
                    );
                    timing.convert_us = convert.elapsed().as_micros() as u64;
                }
                Ok(())
            }
            ResolvedTarget::Window { hwnd_raw, .. } => {
                let hwnd = HWND(*hwnd_raw as *mut core::ffi::c_void);
                let mut rect = RECT::default();
                unsafe {
                    GetWindowRect(hwnd, &mut rect)
                        .map_err(|e| format!("GetWindowRect failed: {e}"))?;
                }
                let src_w = (rect.right - rect.left).max(2) as u32;
                let src_h = (rect.bottom - rect.top).max(2) as u32;

                let (enc_w, enc_h) = compute_encoded_size(
                    src_w,
                    src_h,
                    config.width,
                    config.height,
                    preserves_aspect,
                );
                (timing.width, timing.height) = (enc_w, enc_h);
                let (target_w, target_h) = (enc_w, enc_h);

                unsafe {
                    let win_dc = GetWindowDC(Some(hwnd));
                    if win_dc.is_invalid() {
                        return Err("GetWindowDC failed".to_string());
                    }
                    let surf_res = self.ensure_surface(win_dc, src_w, src_h);
                    let Ok(surface) = surf_res else {
                        let _ = ReleaseDC(Some(hwnd), win_dc);
                        return Err(surf_res
                            .err()
                            .unwrap_or_else(|| "GDI surface error".to_string()));
                    };

                    let mut captured =
                        PrintWindow(hwnd, surface.mem_dc, PW_RENDERFULLCONTENT).as_bool();
                    if !captured {
                        captured = BitBlt(
                            surface.mem_dc,
                            0,
                            0,
                            src_w as i32,
                            src_h as i32,
                            Some(win_dc),
                            0,
                            0,
                            SRCCOPY,
                        )
                        .is_ok();
                    }
                    let _ = ReleaseDC(Some(hwnd), win_dc);
                    if !captured {
                        return Err("PrintWindow and BitBlt both failed".to_string());
                    }

                    let src_bgra = surface.as_bgra_slice();
                    let src_stride = (src_w as usize) * 4;
                    if src_w == target_w && src_h == target_h {
                        let convert = Instant::now();
                        bgra_to_nv12_into(
                            src_bgra,
                            target_w as usize,
                            target_h as usize,
                            src_stride,
                            nv12_buf,
                        );
                        timing.convert_us = convert.elapsed().as_micros() as u64;
                    } else {
                        let scale = Instant::now();
                        scale_bgra_bilinear_into(
                            src_bgra,
                            src_w as usize,
                            src_h as usize,
                            src_stride,
                            target_w as usize,
                            target_h as usize,
                            scaled_bgra_buf,
                        );
                        timing.scale_us = scale.elapsed().as_micros() as u64;
                        let convert = Instant::now();
                        bgra_to_nv12_into(
                            scaled_bgra_buf,
                            target_w as usize,
                            target_h as usize,
                            (target_w as usize) * 4,
                            nv12_buf,
                        );
                        timing.convert_us = convert.elapsed().as_micros() as u64;
                    }
                }
                Ok(())
            }
        }
    }
}

fn setup_wgc_session(
    target: &ResolvedTarget,
    _config: &VideoCaptureConfig,
) -> Result<ActiveWgcState, CaptureBackendError> {
    let (d3d_device, d3d_ctx) = create_d3d11_device()?;
    let dxgi_device: IDXGIDevice = d3d_device
        .cast()
        .map_err(|e| CaptureBackendError::InitializationFailed(format!("cast IDXGIDevice: {e}")))?;

    let winrt_device: IDirect3DDevice = unsafe {
        CreateDirect3D11DeviceFromDXGIDevice(&dxgi_device)
            .map_err(|e| {
                CaptureBackendError::InitializationFailed(format!(
                    "CreateDirect3D11DeviceFromDXGIDevice: {e}"
                ))
            })?
            .cast()
            .map_err(|e| {
                CaptureBackendError::InitializationFailed(format!("cast IDirect3DDevice: {e}"))
            })?
    };

    let interop = factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>().map_err(|e| {
        CaptureBackendError::InitializationFailed(format!(
            "IGraphicsCaptureItemInterop factory: {e}"
        ))
    })?;

    let item: GraphicsCaptureItem = match target {
        ResolvedTarget::Monitor { hmonitor_raw, .. } => {
            let hmon = HMONITOR(*hmonitor_raw as *mut core::ffi::c_void);
            unsafe { interop.CreateForMonitor::<GraphicsCaptureItem>(hmon) }.map_err(|e| {
                CaptureBackendError::TargetUnavailable(format!("CreateForMonitor: {e}"))
            })?
        }
        ResolvedTarget::Window { hwnd_raw, .. } => {
            let hwnd = HWND(*hwnd_raw as *mut core::ffi::c_void);
            unsafe { interop.CreateForWindow::<GraphicsCaptureItem>(hwnd) }.map_err(|e| {
                CaptureBackendError::TargetUnavailable(format!("CreateForWindow: {e}"))
            })?
        }
    };

    let closed_flag = Arc::new(AtomicBool::new(false));
    let closed_flag_handler = closed_flag.clone();
    let _ = item.Closed(&TypedEventHandler::new(move |_, _| {
        closed_flag_handler.store(true, Ordering::SeqCst);
        Ok(())
    }));

    let item_size = item.Size().map_err(|e| {
        CaptureBackendError::InitializationFailed(format!("GraphicsCaptureItem::Size: {e}"))
    })?;

    let frame_pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
        &winrt_device,
        DirectXPixelFormat::B8G8R8A8UIntNormalized,
        2,
        item_size,
    )
    .map_err(|e| {
        CaptureBackendError::InitializationFailed(format!(
            "Direct3D11CaptureFramePool::CreateFreeThreaded: {e}"
        ))
    })?;

    let frame_arrived_flag = Arc::new(AtomicBool::new(false));
    let arrived_handler = frame_arrived_flag.clone();
    let _ = frame_pool.FrameArrived(&TypedEventHandler::new(move |_, _| {
        arrived_handler.store(true, Ordering::SeqCst);
        Ok(())
    }));

    let session = frame_pool.CreateCaptureSession(&item).map_err(|e| {
        CaptureBackendError::InitializationFailed(format!("CreateCaptureSession: {e}"))
    })?;
    // Disable yellow capture border on Windows 11 when supported (best-effort)
    let _ = session.SetIsBorderRequired(false);
    session.StartCapture().map_err(|e| {
        CaptureBackendError::InitializationFailed(format!(
            "GraphicsCaptureSession::StartCapture: {e}"
        ))
    })?;

    Ok(ActiveWgcState {
        d3d_device,
        d3d_ctx,
        winrt_device,
        _item: item,
        frame_pool,
        session,
        closed_flag,
        frame_arrived_flag,
        replacement: None,
        staging_tex: None,
        last_pool_size: item_size,
        started_at: Instant::now(),
    })
}

fn create_d3d11_device() -> Result<(ID3D11Device, ID3D11DeviceContext), CaptureBackendError> {
    let mut device: Option<ID3D11Device> = None;
    let mut ctx: Option<ID3D11DeviceContext> = None;

    let hr = unsafe {
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            windows::Win32::Foundation::HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut ctx),
        )
    };

    if hr.is_err() {
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_WARP,
                windows::Win32::Foundation::HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut ctx),
            )
            .map_err(|e| {
                CaptureBackendError::InitializationFailed(format!("D3D11CreateDevice: {e}"))
            })?;
        }
    }

    match (device, ctx) {
        (Some(d), Some(c)) => Ok((d, c)),
        _ => Err(CaptureBackendError::InitializationFailed(
            "D3D11CreateDevice returned null device/context".to_string(),
        )),
    }
}

fn create_staging_texture(
    device: &ID3D11Device,
    width: u32,
    height: u32,
    format: DXGI_FORMAT,
) -> Result<ID3D11Texture2D, CaptureBackendError> {
    let desc = D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: format,
        SampleDesc: windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC {
            Count: 1,
            Quality: 0,
        },
        Usage: D3D11_USAGE_STAGING,
        BindFlags: 0,
        CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
        MiscFlags: 0,
    };

    let mut tex: Option<ID3D11Texture2D> = None;
    unsafe {
        device
            .CreateTexture2D(&desc, None, Some(&mut tex))
            .map_err(|e| {
                CaptureBackendError::InitializationFailed(format!("CreateTexture2D(staging): {e}"))
            })?;
    }
    tex.ok_or_else(|| {
        CaptureBackendError::InitializationFailed("CreateTexture2D returned null".to_string())
    })
}

fn compute_encoded_size(
    src_w: u32,
    src_h: u32,
    max_w: u32,
    max_h: u32,
    _preserves_aspect: bool,
) -> (u32, u32) {
    fit_macroblock_dimensions(src_w, src_h, max_w, max_h, false)
}

fn append_capture_log(msg: &str) {
    let path = std::env::temp_dir().join("quickscreen-capture.log");
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "[QuickScreen Capture] {msg}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quickscreen_win_kit::{FrameTiming, StreamQualityTier, VideoCodec};

    // Windows runners exercise the real synchronous MFT without capturing a
    // desktop, requiring a virtual monitor or contacting any receiver.
    #[test]
    fn software_worker_recycles_planes_and_restarts_with_idr() {
        let send = Arc::new(LatestInput::<Prepared>::default());
        let recv = send.clone();
        let (reply, results) = std::sync::mpsc::channel();
        let (out, frames) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let _ro = EncoderRuntime(unsafe { RoInitialize(RO_INIT_MULTITHREADED).is_ok() });
            let encoder =
                MfVideoEncoder::new_software_sync(640, 360, 30, VideoCodec::H264, 4000).unwrap();
            encode_jobs(
                encoder,
                recv,
                reply,
                Arc::new(AtomicBool::new(true)),
                Arc::new(AtomicBool::new(true)),
                Arc::new(move |f| {
                    out.send(f).unwrap();
                }),
                Arc::default(),
            );
        });
        let mut buffer = Vec::new();
        for i in 0..24 {
            let (width, height, fps) = if i < 12 {
                (640, 360, if i < 6 { 30 } else { 20 })
            } else {
                (1280, 720, 20)
            };
            let config = VideoCaptureConfig {
                width,
                height,
                fps,
                codec: VideoCodec::H264,
                quality_tier: StreamQualityTier::High,
                bitrate_kbps: 4000,
            };
            buffer.resize((width * height * 3 / 2) as usize, 128);
            buffer[..(width * height) as usize].fill((80 + i) as u8);
            let start = Instant::now();
            assert!(send.replace(Prepared {
                config,
                pixels: buffer,
                timing: FrameTiming {
                    width,
                    height,
                    gop_frames: 2 * fps,
                    ..Default::default()
                },
                pts_ms: i * 50,
                start,
                ready: start,
                tag: "test",
            }).is_none());
            let r = results.recv_timeout(Duration::from_secs(10)).unwrap();
            assert!(r.software && !r.failed);
            buffer = r.buffer.unwrap();
            if i > 0 {
                assert!(!buffer.is_empty());
            }
        }
        send.close();
        worker.join().unwrap();
        let frames: Vec<_> = frames.into_iter().collect();
        for (i, f) in frames.iter().enumerate() {
            assert_eq!(f.frame_id, i as u32);
        }
        let changed = frames.iter().find(|f| !f.is_codec_config && f.pts_ms == 300).unwrap();
        assert_eq!((changed.timing.fps,changed.timing.refresh_request),(20,0));
        assert_eq!(frames.iter().filter(|f| f.is_codec_config && f.timing.width == 640).count(),1);
        for (width, fps) in [(640, 30), (1280, 20)] {
            let first = frames
                .iter()
                .find(|f| !f.is_codec_config && f.timing.width == width)
                .unwrap();
            assert!(first.is_keyframe);
            assert_eq!(first.timing.fps, fps);
            println!("{}p controls requested={} accepted={} verified={}", first.timing.height,
                first.timing.controls_requested, first.timing.controls_accepted, first.timing.controls_verified);
            assert_eq!(first.timing.controls_verified & !first.timing.controls_requested, 0);
        }
    }
}
