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
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
    D3D11_MAP_READ, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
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

use crate::nal_annexb::{bgra_to_nv12_into, fit_macroblock_dimensions, scale_bgra_bilinear_into};
use crate::win::display_enum::WinDisplayEnumerator;
use crate::win::mf_encoder::MfVideoEncoder;

/// `PW_RENDERFULLCONTENT` (Windows 8.1+) captures DWM/DirectComposition window contents cleanly.
const PW_RENDERFULLCONTENT: PRINT_WINDOW_FLAGS = PRINT_WINDOW_FLAGS(2);

/// Native Windows WGC (+ automatic GDI fallback) + Media Foundation `ScreenCaptureBackend`.
pub struct WinScreenCaptureBackend {
    clock: SessionMediaClock,
    running: Arc<AtomicBool>,
    force_keyframe: Arc<AtomicBool>,
    target_bitrate_kbps: Arc<AtomicU32>,
    bitrate_dirty: Arc<AtomicBool>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl WinScreenCaptureBackend {
    pub fn new(clock: SessionMediaClock) -> Self {
        Self {
            clock,
            running: Arc::new(AtomicBool::new(false)),
            force_keyframe: Arc::new(AtomicBool::new(true)),
            target_bitrate_kbps: Arc::new(AtomicU32::new(16_000)),
            bitrate_dirty: Arc::new(AtomicBool::new(false)),
            worker: Mutex::new(None),
        }
    }
}

#[async_trait]
impl ScreenCaptureBackend for WinScreenCaptureBackend {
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
            } => {
                let mon = WinDisplayEnumerator::find_monitor_by_id(id).ok_or_else(|| {
                    CaptureBackendError::TargetUnavailable(format!(
                        "找不到显示器 ID {id} 对应的 HMONITOR"
                    ))
                })?;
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
        let bitrate_dirty = self.bitrate_dirty.clone();
        let clock = self.clock.clone();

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
                        bitrate_dirty,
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
    bitrate_dirty: Arc<AtomicBool>,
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

    let mut encoder = match MfVideoEncoder::new(
        init_enc_w,
        init_enc_h,
        config.fps,
        config.codec,
        config.bitrate_kbps,
    ) {
        Ok(enc) => enc,
        Err(err) => {
            if let Some(wgc) = wgc_opt.take() {
                wgc.close();
            }
            let _ = init_tx.send(Err(err));
            if ro_inited {
                unsafe { RoUninitialize() };
            }
            return;
        }
    };

    let _ = init_tx.send(Ok(()));

    append_capture_log(&format!(
        "Capture started: mode={} src={}x{} -> enc={}x{}@{}fps codec={:?} ({})",
        if wgc_opt.is_some() { "WGC" } else { "GDI" },
        init_src_w,
        init_src_h,
        init_enc_w,
        init_enc_h,
        config.fps,
        config.codec,
        encoder.input_layout_summary()
    ));

    let mut gdi_capturer = GdiCapturer::new();
    let mut scaled_bgra_buf: Vec<u8> = Vec::new();
    let mut nv12_buf: Vec<u8> = Vec::new();
    let mut has_cached_nv12 = false;
    let mut emitted_video_frames: u64 = 0;
    let mut encode_error_count: u32 = 0;
    let mut last_encode_time = Instant::now() - Duration::from_secs(1);
    let frame_interval = Duration::from_micros(1_000_000 / config.fps.clamp(1, 120) as u64);

    while running.load(Ordering::SeqCst) {
        // Detect target window closure via both WinRT Closed event and Win32 IsWindow()
        let wgc_closed = wgc_opt
            .as_ref()
            .is_some_and(|w| w.closed_flag.load(Ordering::SeqCst));
        let window_closed = wgc_closed
            || target_hwnd.is_some_and(|h| unsafe { !IsWindow(Some(h)).as_bool() });
        if window_closed {
            if let Some(cb) = &on_closed_cb {
                cb();
            }
            break;
        }

        if bitrate_dirty.swap(false, Ordering::SeqCst) {
            encoder.update_bitrate(target_bitrate_kbps.load(Ordering::Relaxed));
        }

        // Primary path: Windows Graphics Capture (WGC) with automatic live failover to GDI
        if let Some(wgc) = wgc_opt.as_mut() {
            let mut failover_reason: Option<String> = None;

            match wgc.frame_pool.TryGetNextFrame() {
                Ok(frame) => {
                    let content_size = frame.ContentSize().unwrap_or(wgc.last_pool_size);
                    if content_size.Width > 0 && content_size.Height > 0 {
                        if content_size.Width != wgc.last_pool_size.Width
                            || content_size.Height != wgc.last_pool_size.Height
                        {
                            let _ = wgc.frame_pool.Recreate(
                                &wgc.winrt_device,
                                DirectXPixelFormat::B8G8R8A8UIntNormalized,
                                2,
                                content_size,
                            );
                            wgc.last_pool_size = content_size;
                        }

                        match extract_wgc_frame_to_nv12(
                            wgc,
                            &frame,
                            content_size,
                            &config,
                            preserves_aspect,
                            &target_bitrate_kbps,
                            &mut encoder,
                            &mut scaled_bgra_buf,
                            &mut nv12_buf,
                        ) {
                            Ok(()) => {
                                has_cached_nv12 = true;
                                encode_and_emit_frame(
                                    &mut encoder,
                                    &nv12_buf,
                                    &clock,
                                    &force_keyframe,
                                    &on_frame,
                                    &mut emitted_video_frames,
                                    &mut encode_error_count,
                                    &mut last_encode_time,
                                    "WGC",
                                );
                            }
                            Err(reason) => {
                                failover_reason = Some(reason);
                            }
                        }
                    }
                    let _ = frame.Close();
                }
                Err(_) => {
                    // If WGC has delivered 0 mapped frames after 300ms (common on virtual display
                    // adapters or x64-on-ARM64 Prism emulation), switch live to GDI capture.
                    if !has_cached_nv12 && wgc.started_at.elapsed() >= Duration::from_millis(300) {
                        let arrived = wgc.frame_arrived_flag.load(Ordering::SeqCst);
                        failover_reason = Some(format!(
                            "WGC produced 0 frames within 300ms (frame_arrived={arrived})"
                        ));
                    } else if has_cached_nv12 {
                        // WGC is damage-driven: re-feed cached NV12 during startup flush,
                        // explicit FORCE_IDR, and 4 Hz idle keepalive.
                        let want_idr = force_keyframe.load(Ordering::SeqCst);
                        let startup_flush = emitted_video_frames < 8
                            && last_encode_time.elapsed() >= Duration::from_millis(20);
                        let idle_keepalive = last_encode_time.elapsed() >= Duration::from_millis(250);
                        if want_idr || startup_flush || idle_keepalive {
                            encode_and_emit_frame(
                                &mut encoder,
                                &nv12_buf,
                                &clock,
                                &force_keyframe,
                                &on_frame,
                                &mut emitted_video_frames,
                                &mut encode_error_count,
                                &mut last_encode_time,
                                "WGC-cached",
                            );
                        }
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    } else {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                }
            }

            if let Some(reason) = failover_reason {
                append_capture_log(&format!(
                    "Switching live from WGC to GDI BitBlt/PrintWindow fallback: {reason}"
                ));
                if let Some(old_wgc) = wgc_opt.take() {
                    old_wgc.close();
                }
                // Fall through immediately to capture the first GDI frame right now.
            } else {
                std::thread::sleep(frame_interval.min(Duration::from_millis(8)));
                continue;
            }
        }

        // Fallback path: GDI StretchBlt (Monitor) / PrintWindow+BitBlt (Window)
        let loop_start = Instant::now();
        match gdi_capturer.capture_to_nv12(
            &target,
            &config,
            preserves_aspect,
            &target_bitrate_kbps,
            &mut encoder,
            &mut scaled_bgra_buf,
            &mut nv12_buf,
        ) {
            Ok(()) => {
                has_cached_nv12 = true;
                encode_and_emit_frame(
                    &mut encoder,
                    &nv12_buf,
                    &clock,
                    &force_keyframe,
                    &on_frame,
                    &mut emitted_video_frames,
                    &mut encode_error_count,
                    &mut last_encode_time,
                    "GDI",
                );
            }
            Err(err) => {
                if encode_error_count < 8 {
                    append_capture_log(&format!("GDI capture frame error: {err}"));
                }
                encode_error_count = encode_error_count.saturating_add(1);
                if has_cached_nv12 && last_encode_time.elapsed() >= Duration::from_millis(250) {
                    encode_and_emit_frame(
                        &mut encoder,
                        &nv12_buf,
                        &clock,
                        &force_keyframe,
                        &on_frame,
                        &mut emitted_video_frames,
                        &mut encode_error_count,
                        &mut last_encode_time,
                        "GDI-cached",
                    );
                }
            }
        }

        let elapsed = loop_start.elapsed();
        if elapsed < frame_interval {
            std::thread::sleep(frame_interval - elapsed);
        }
    }

    if let Some(wgc) = wgc_opt.take() {
        wgc.close();
    }
    drop(gdi_capturer);
    drop(encoder);
    if ro_inited {
        unsafe { RoUninitialize() };
    }
}

#[allow(clippy::too_many_arguments)]
fn extract_wgc_frame_to_nv12(
    wgc: &mut ActiveWgcState,
    frame: &windows::Graphics::Capture::Direct3D11CaptureFrame,
    content_size: windows::Graphics::SizeInt32,
    config: &VideoCaptureConfig,
    preserves_aspect: bool,
    target_bitrate_kbps: &AtomicU32,
    encoder: &mut MfVideoEncoder,
    scaled_bgra_buf: &mut Vec<u8>,
    nv12_buf: &mut Vec<u8>,
) -> Result<(), String> {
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

    let src_w = (content_size.Width as u32).min(desc.Width).max(2);
    let src_h = (content_size.Height as u32).min(desc.Height).max(2);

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

    let (enc_w, enc_h) = compute_encoded_size(
        src_w,
        src_h,
        config.width,
        config.height,
        preserves_aspect,
    );
    ensure_encoder_dimensions(encoder, enc_w, enc_h, config, target_bitrate_kbps);

    unsafe {
        wgc.d3d_ctx.CopyResource(staging, &src_tex);
        let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
        wgc.d3d_ctx
            .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
            .map_err(|e| format!("ID3D11DeviceContext::Map failed: {e}"))?;

        let stride = mapped.RowPitch as usize;
        let total_bytes = stride * (src_h as usize);
        if mapped.pData.is_null() || total_bytes < (src_w as usize) * 4 {
            wgc.d3d_ctx.Unmap(staging, 0);
            return Err("Map returned null pData or invalid RowPitch".to_string());
        }
        let raw_bgra = std::slice::from_raw_parts(mapped.pData as *const u8, total_bytes);

        let (target_w, target_h) = encoder.dimensions();
        if src_w == target_w && src_h == target_h {
            bgra_to_nv12_into(
                raw_bgra,
                target_w as usize,
                target_h as usize,
                stride,
                nv12_buf,
            );
        } else {
            scale_bgra_bilinear_into(
                raw_bgra,
                src_w as usize,
                src_h as usize,
                stride,
                target_w as usize,
                target_h as usize,
                scaled_bgra_buf,
            );
            bgra_to_nv12_into(
                scaled_bgra_buf,
                target_w as usize,
                target_h as usize,
                (target_w as usize) * 4,
                nv12_buf,
            );
        }

        wgc.d3d_ctx.Unmap(staging, 0);
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn encode_and_emit_frame(
    encoder: &mut MfVideoEncoder,
    nv12_buf: &[u8],
    clock: &SessionMediaClock,
    force_keyframe: &AtomicBool,
    on_frame: &VideoFrameCallback,
    emitted_video_frames: &mut u64,
    encode_error_count: &mut u32,
    last_encode_time: &mut Instant,
    tag: &str,
) {
    if force_keyframe.swap(false, Ordering::SeqCst) || *emitted_video_frames == 0 {
        encoder.request_key_frame();
    }

    let pts_ms = clock.pts_ms();
    match encoder.encode_nv12(nv12_buf, pts_ms) {
        Ok(encoded_frames) => {
            *last_encode_time = Instant::now();
            for ef in encoded_frames {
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
            *last_encode_time = Instant::now();
            if *encode_error_count < 8 {
                append_capture_log(&format!("encode_nv12({tag}) error: {err}"));
            }
            *encode_error_count = encode_error_count.saturating_add(1);
        }
    }
}

fn ensure_encoder_dimensions(
    encoder: &mut MfVideoEncoder,
    enc_w: u32,
    enc_h: u32,
    config: &VideoCaptureConfig,
    target_bitrate_kbps: &AtomicU32,
) {
    if encoder.dimensions() != (enc_w, enc_h) {
        let cur_bps = target_bitrate_kbps.load(Ordering::Relaxed);
        if let Ok(new_enc) = MfVideoEncoder::new(enc_w, enc_h, config.fps, config.codec, cur_bps) {
            *encoder = new_enc;
        }
    }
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
            let bitmap = CreateDIBSection(
                Some(mem_dc),
                &bmi,
                DIB_RGB_COLORS,
                &mut bits_ptr,
                None,
                0,
            )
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

    fn ensure_surface(&mut self, ref_dc: HDC, width: u32, height: u32) -> Result<&GdiSurface, String> {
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
        target_bitrate_kbps: &AtomicU32,
        encoder: &mut MfVideoEncoder,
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
                ensure_encoder_dimensions(encoder, enc_w, enc_h, config, target_bitrate_kbps);
                let (target_w, target_h) = encoder.dimensions();

                unsafe {
                    let screen_dc = GetDC(None);
                    if screen_dc.is_invalid() {
                        return Err("GetDC(NULL) failed".to_string());
                    }

                    let surf_res = self.ensure_surface(screen_dc, target_w, target_h);
                    let Ok(surface) = surf_res else {
                        let _ = ReleaseDC(None, screen_dc);
                        return Err(surf_res.err().unwrap_or_else(|| "GDI surface error".to_string()));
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

                    bgra_to_nv12_into(
                        surface.as_bgra_slice(),
                        target_w as usize,
                        target_h as usize,
                        (target_w as usize) * 4,
                        nv12_buf,
                    );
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
                ensure_encoder_dimensions(encoder, enc_w, enc_h, config, target_bitrate_kbps);
                let (target_w, target_h) = encoder.dimensions();

                unsafe {
                    let win_dc = GetWindowDC(Some(hwnd));
                    if win_dc.is_invalid() {
                        return Err("GetWindowDC failed".to_string());
                    }
                    let surf_res = self.ensure_surface(win_dc, src_w, src_h);
                    let Ok(surface) = surf_res else {
                        let _ = ReleaseDC(Some(hwnd), win_dc);
                        return Err(surf_res.err().unwrap_or_else(|| "GDI surface error".to_string()));
                    };

                    let mut captured = PrintWindow(hwnd, surface.mem_dc, PW_RENDERFULLCONTENT).as_bool();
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
                        bgra_to_nv12_into(
                            src_bgra,
                            target_w as usize,
                            target_h as usize,
                            src_stride,
                            nv12_buf,
                        );
                    } else {
                        scale_bgra_bilinear_into(
                            src_bgra,
                            src_w as usize,
                            src_h as usize,
                            src_stride,
                            target_w as usize,
                            target_h as usize,
                            scaled_bgra_buf,
                        );
                        bgra_to_nv12_into(
                            scaled_bgra_buf,
                            target_w as usize,
                            target_h as usize,
                            (target_w as usize) * 4,
                            nv12_buf,
                        );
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
