//! Native Windows WASAPI audio capture backend (`SystemGlobal` loopback +
//! Windows 10 20348+ / Windows 11 `ActivateAudioInterfaceAsync` Process-Tree Loopback).
//!
//! Outputs 48kHz 16-bit Stereo PCM (`20ms = 3840 bytes`) stamped on `SessionMediaClock`.
//! Privacy guarantee: when `AudioCaptureScope::ProcessTree` is requested on an unsupported OS
//! or activation fails, returns `Err(AudioBackendError::ProcessLoopbackUnsupported)` and
//! NEVER falls back to global system loopback.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use async_trait::async_trait;
use quickscreen_win_kit::{
    AudioBackendError, AudioCaptureBackend, AudioCaptureScope, AudioPacketCallback,
    EncodedAudioPacket, SessionMediaClock,
};
use windows::core::{implement, Interface, Ref, HRESULT};
use windows::Win32::Media::Audio::{
    eConsole, eRender, ActivateAudioInterfaceAsync, IActivateAudioInterfaceAsyncOperation,
    IActivateAudioInterfaceCompletionHandler, IActivateAudioInterfaceCompletionHandler_Impl,
    IAudioCaptureClient, IAudioClient, IMMDeviceEnumerator, MMDeviceEnumerator,
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
    AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
    AUDIOCLIENT_ACTIVATION_PARAMS, AUDIOCLIENT_ACTIVATION_PARAMS_0,
    AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK, AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS,
    PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE, VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
    WAVEFORMATEX, WAVE_FORMAT_PCM,
};
use windows::Win32::System::Com::StructuredStorage::{
    PROPVARIANT, PROPVARIANT_0, PROPVARIANT_0_0, PROPVARIANT_0_0_0,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, IAgileObject, IAgileObject_Impl, BLOB,
    CLSCTX_ALL, COINIT_MULTITHREADED,
};
use windows::Win32::System::Variant::VT_BLOB;

use crate::win::mute_guardian::WinMuteGuardian;

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: u16 = 2;
const BITS_PER_SAMPLE: u16 = 16;
const BYTES_PER_FRAME: usize = (CHANNELS as usize) * ((BITS_PER_SAMPLE / 8) as usize);
/// 20ms at 48kHz 16-bit Stereo = 960 frames * 4 bytes = 3840 bytes.
const PACKET_BYTES_20MS: usize = 3_840;

/// Native Windows WASAPI audio capture backend with crash-safe [`WinMuteGuardian`].
pub struct WinAudioCaptureBackend {
    clock: SessionMediaClock,
    mute_guardian: Arc<WinMuteGuardian>,
    running: Arc<AtomicBool>,
    active_scope: Mutex<Option<AudioCaptureScope>>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl WinAudioCaptureBackend {
    pub fn new(clock: SessionMediaClock) -> Self {
        Self {
            clock,
            mute_guardian: Arc::new(WinMuteGuardian::new()),
            running: Arc::new(AtomicBool::new(false)),
            active_scope: Mutex::new(None),
            worker: Mutex::new(None),
        }
    }

    pub fn mute_guardian(&self) -> Arc<WinMuteGuardian> {
        self.mute_guardian.clone()
    }
}

#[async_trait]
impl AudioCaptureBackend for WinAudioCaptureBackend {
    fn is_primary_tap_active(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    async fn start_capture(
        &self,
        scope: AudioCaptureScope,
        mute_local_output: bool,
        on_packet: AudioPacketCallback,
    ) -> Result<(), AudioBackendError> {
        self.stop_capture();

        let running = self.running.clone();
        running.store(true, Ordering::SeqCst);

        let clock = self.clock.clone();
        let scope_for_thread = scope.clone();
        let (init_tx, init_rx) = std::sync::mpsc::channel::<Result<(), AudioBackendError>>();

        let init_tx_panic = init_tx.clone();
        let handle = std::thread::Builder::new()
            .name("quickscreen-wasapi-audio".to_string())
            .spawn(move || {
                let panic_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    run_wasapi_worker(scope_for_thread, clock, on_packet, running, init_tx);
                }));
                if let Err(payload) = panic_res {
                    let msg = if let Some(s) = payload.downcast_ref::<&str>() {
                        (*s).to_string()
                    } else if let Some(s) = payload.downcast_ref::<String>() {
                        s.clone()
                    } else {
                        "unknown panic payload".to_string()
                    };
                    let _ = init_tx_panic.send(Err(AudioBackendError::InitializationFailed(
                        format!("WASAPI worker panicked: {msg}"),
                    )));
                }
            })
            .map_err(|e| {
                self.running.store(false, Ordering::SeqCst);
                AudioBackendError::InitializationFailed(format!("spawn WASAPI thread: {e}"))
            })?;

        let init_res = tokio::task::spawn_blocking(move || {
            init_rx
                .recv_timeout(Duration::from_secs(5))
                .unwrap_or_else(|_| {
                    Err(AudioBackendError::InitializationFailed(
                        "WASAPI audio initialization timed out".to_string(),
                    ))
                })
        })
        .await
        .map_err(|e| AudioBackendError::InitializationFailed(format!("join audio init: {e}")))?;

        match init_res {
            Ok(()) => {
                *self.active_scope.lock().unwrap() = Some(scope.clone());
                *self.worker.lock().unwrap() = Some(handle);
                if mute_local_output {
                    if let Err(error) = self.apply_mute_for_scope(&scope, true) {
                        self.stop_capture();
                        return Err(error);
                    }
                }
                Ok(())
            }
            Err(err) => {
                self.running.store(false, Ordering::SeqCst);
                let _ = handle.join();
                Err(err)
            }
        }
    }

    fn update_mute_local_output(&self, muted: bool) -> Result<(), AudioBackendError> {
        let scope = self.active_scope.lock().unwrap().clone();
        if let Some(scope) = scope {
            self.apply_mute_for_scope(&scope, muted)
        } else {
            if !muted {
                self.mute_guardian.restore_all();
            }
            Ok(())
        }
    }

    fn stop_capture(&self) {
        self.running.store(false, Ordering::SeqCst);
        if let Some(handle) = self.worker.lock().unwrap().take() {
            let _ = handle.join();
        }
        *self.active_scope.lock().unwrap() = None;
        self.mute_guardian.restore_all();
    }
}

impl WinAudioCaptureBackend {
    fn apply_mute_for_scope(
        &self,
        scope: &AudioCaptureScope,
        muted: bool,
    ) -> Result<(), AudioBackendError> {
        match scope {
            AudioCaptureScope::SystemGlobal => self.mute_guardian.set_system_muted(muted),
            AudioCaptureScope::ProcessTree { pid, .. } => {
                self.mute_guardian.set_process_muted(*pid, muted)
            }
        }
    }
}

#[implement(IActivateAudioInterfaceCompletionHandler, IAgileObject)]
struct ProcessLoopbackCompletionHandler {
    done: Arc<(Mutex<Option<HRESULT>>, Condvar)>,
}

impl IAgileObject_Impl for ProcessLoopbackCompletionHandler_Impl {}

impl IActivateAudioInterfaceCompletionHandler_Impl for ProcessLoopbackCompletionHandler_Impl {
    fn ActivateCompleted(
        &self,
        activateoperation: Ref<'_, IActivateAudioInterfaceAsyncOperation>,
    ) -> windows::core::Result<()> {
        let hr = if let Some(op) = activateoperation.as_ref() {
            let mut activate_hr = HRESULT(0);
            let mut iface = None;
            unsafe {
                let _ = op.GetActivateResult(&mut activate_hr, &mut iface);
            }
            activate_hr
        } else {
            windows::Win32::Foundation::E_FAIL
        };

        let (lock, cv) = &*self.done;
        let mut guard = lock.lock().unwrap();
        *guard = Some(hr);
        cv.notify_all();
        Ok(())
    }
}

fn run_wasapi_worker(
    scope: AudioCaptureScope,
    clock: SessionMediaClock,
    on_packet: AudioPacketCallback,
    running: Arc<AtomicBool>,
    init_tx: std::sync::mpsc::Sender<Result<(), AudioBackendError>>,
) {
    let com_inited = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).is_ok() };

    let client_res = match &scope {
        AudioCaptureScope::SystemGlobal => create_global_loopback_client(),
        AudioCaptureScope::ProcessTree { pid, .. } => create_process_loopback_client(*pid),
    };

    let (audio_client, capture_client) = match client_res {
        Ok(pair) => pair,
        Err(err) => {
            let _ = init_tx.send(Err(err));
            if com_inited {
                unsafe { CoUninitialize() };
            }
            return;
        }
    };

    if let Err(e) = unsafe { audio_client.Start() } {
        let _ = init_tx.send(Err(AudioBackendError::InitializationFailed(format!(
            "IAudioClient::Start failed: {e}"
        ))));
        if com_inited {
            unsafe { CoUninitialize() };
        }
        return;
    }

    let _ = init_tx.send(Ok(()));

    let mut pending_pcm: Vec<u8> = Vec::with_capacity(PACKET_BYTES_20MS * 4);

    while running.load(Ordering::SeqCst) {
        let mut got_any = false;
        loop {
            let packet_frames = unsafe { capture_client.GetNextPacketSize().unwrap_or(0) };
            if packet_frames == 0 {
                break;
            }
            got_any = true;

            let mut data_ptr: *mut u8 = std::ptr::null_mut();
            let mut num_frames: u32 = 0;
            let mut flags: u32 = 0;

            let hr = unsafe {
                capture_client.GetBuffer(&mut data_ptr, &mut num_frames, &mut flags, None, None)
            };
            if hr.is_err() {
                break;
            }

            let byte_len = (num_frames as usize) * BYTES_PER_FRAME;
            if byte_len > 0 {
                let is_silent = (flags & (AUDCLNT_BUFFERFLAGS_SILENT.0 as u32)) != 0;
                if is_silent || data_ptr.is_null() {
                    pending_pcm.resize(pending_pcm.len() + byte_len, 0);
                } else {
                    let slice = unsafe { std::slice::from_raw_parts(data_ptr, byte_len) };
                    pending_pcm.extend_from_slice(slice);
                }
            }

            unsafe {
                let _ = capture_client.ReleaseBuffer(num_frames);
            }

            while pending_pcm.len() >= PACKET_BYTES_20MS {
                let chunk: Vec<u8> = pending_pcm.drain(..PACKET_BYTES_20MS).collect();
                on_packet(EncodedAudioPacket {
                    pts_ms: clock.pts_ms(),
                    sample_rate: SAMPLE_RATE,
                    channels: CHANNELS,
                    payload: chunk,
                });
            }
        }

        if !got_any {
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    unsafe {
        let _ = audio_client.Stop();
    }
    if com_inited {
        unsafe { CoUninitialize() };
    }
}

fn target_wave_format() -> WAVEFORMATEX {
    WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: CHANNELS,
        nSamplesPerSec: SAMPLE_RATE,
        nAvgBytesPerSec: SAMPLE_RATE * (BYTES_PER_FRAME as u32),
        nBlockAlign: BYTES_PER_FRAME as u16,
        wBitsPerSample: BITS_PER_SAMPLE,
        cbSize: 0,
    }
}

fn create_global_loopback_client() -> Result<(IAudioClient, IAudioCaptureClient), AudioBackendError>
{
    unsafe {
        let enumerator: IMMDeviceEnumerator =
            CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| {
                AudioBackendError::InitializationFailed(format!("MMDeviceEnumerator: {e}"))
            })?;
        let device = enumerator
            .GetDefaultAudioEndpoint(eRender, eConsole)
            .map_err(|e| {
                AudioBackendError::InitializationFailed(format!("GetDefaultAudioEndpoint: {e}"))
            })?;
        let client: IAudioClient = device
            .Activate(CLSCTX_ALL, None)
            .map_err(|e| AudioBackendError::InitializationFailed(format!("Activate IAudioClient: {e}")))?;

        let fmt = target_wave_format();
        let flags = AUDCLNT_STREAMFLAGS_LOOPBACK
            | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
            | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
        // 100ms buffer duration in 100-nanosecond units
        let buffer_duration_100ns = 1_000_000i64;

        client
            .Initialize(AUDCLNT_SHAREMODE_SHARED, flags, buffer_duration_100ns, 0, &fmt, None)
            .map_err(|e| {
                AudioBackendError::InitializationFailed(format!(
                    "IAudioClient::Initialize(LOOPBACK): {e}"
                ))
            })?;

        let capture: IAudioCaptureClient = client.GetService().map_err(|e| {
            AudioBackendError::InitializationFailed(format!("GetService(IAudioCaptureClient): {e}"))
        })?;

        Ok((client, capture))
    }
}

/// Activates Windows 10 20348+ / Windows 11 per-process-tree WASAPI loopback.
///
/// If unsupported or activation fails, ALWAYS returns `Err(AudioBackendError::ProcessLoopbackUnsupported)`
/// and NEVER falls back to global system audio!
fn create_process_loopback_client(
    target_pid: u32,
) -> Result<(IAudioClient, IAudioCaptureClient), AudioBackendError> {
    if target_pid == 0 {
        return Err(AudioBackendError::ProcessLoopbackUnsupported);
    }

    unsafe {
        let mut params = AUDIOCLIENT_ACTIVATION_PARAMS {
            ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
            Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
                ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS {
                    TargetProcessId: target_pid,
                    ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE,
                },
            },
        };

        // Wrap in ManuallyDrop so Drop/PropVariantClear does NOT call CoTaskMemFree on stack `params`.
        let prop = std::mem::ManuallyDrop::new(PROPVARIANT {
            Anonymous: PROPVARIANT_0 {
                Anonymous: std::mem::ManuallyDrop::new(PROPVARIANT_0_0 {
                    vt: VT_BLOB,
                    wReserved1: 0,
                    wReserved2: 0,
                    wReserved3: 0,
                    Anonymous: PROPVARIANT_0_0_0 {
                        blob: BLOB {
                            cbSize: std::mem::size_of::<AUDIOCLIENT_ACTIVATION_PARAMS>() as u32,
                            pBlobData: &mut params as *mut AUDIOCLIENT_ACTIVATION_PARAMS as *mut u8,
                        },
                    },
                }),
            },
        });

        let done = Arc::new((Mutex::new(None::<HRESULT>), Condvar::new()));
        let handler: IActivateAudioInterfaceCompletionHandler =
            ProcessLoopbackCompletionHandler { done: done.clone() }.into();

        let op = ActivateAudioInterfaceAsync(
            VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
            &IAudioClient::IID,
            Some(&*prop),
            &handler,
        )
        .map_err(|_| AudioBackendError::ProcessLoopbackUnsupported)?;

        // Wait up to 3 seconds for async COM activation completion
        let (lock, cv) = &*done;
        let mut guard = lock.lock().unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while guard.is_none() {
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            if remaining.is_zero() {
                return Err(AudioBackendError::ProcessLoopbackUnsupported);
            }
            let (g, _) = cv.wait_timeout(guard, remaining).unwrap();
            guard = g;
        }
        let result_hr = guard.unwrap_or(windows::Win32::Foundation::E_FAIL);
        drop(guard);

        if result_hr.is_err() {
            return Err(AudioBackendError::ProcessLoopbackUnsupported);
        }

        let mut activate_hr = HRESULT(0);
        let mut unk = None;
        op.GetActivateResult(&mut activate_hr, &mut unk)
            .map_err(|_| AudioBackendError::ProcessLoopbackUnsupported)?;
        if activate_hr.is_err() {
            return Err(AudioBackendError::ProcessLoopbackUnsupported);
        }
        let client: IAudioClient = unk
            .and_then(|u| u.cast::<IAudioClient>().ok())
            .ok_or(AudioBackendError::ProcessLoopbackUnsupported)?;

        let fmt = target_wave_format();
        let flags = AUDCLNT_STREAMFLAGS_LOOPBACK
            | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
            | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

        client
            .Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1_000_000, 0, &fmt, None)
            .map_err(|_| AudioBackendError::ProcessLoopbackUnsupported)?;

        let capture: IAudioCaptureClient = client
            .GetService()
            .map_err(|_| AudioBackendError::ProcessLoopbackUnsupported)?;

        Ok((client, capture))
    }
}
