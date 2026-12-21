use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, CString};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::raw::c_char;
use std::path::Path;
use std::ptr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::Duration;

use serde_json::json;
use tokio::runtime::Runtime;
use tokio::sync::{broadcast, mpsc, watch};

use crate::auth::{compute_pin_hmac, validate_pin_format, verify_pin_hmac};
use crate::discovery::PreemptionPolicy;
use crate::media::{AssembledFrame, FrameAssembler, MediaPacketizer, MAX_NACK_SEQS};
use crate::quick_code::{
    decode_quick_code, encode_quick_code, parse_connect_target, QuickCodeError,
};
use crate::session::{
    CastMode, ReceiverConfig, ReceiverEvent, ReceiverServer, SenderClient, SenderConfig,
    SenderEvent, SessionError, TransportMode,
};
use crate::tls::DeviceTlsIdentity;

pub const QS_OK: i32 = 0;
pub const QS_ERR_NULL_ARG: i32 = -1;
pub const QS_ERR_INVALID_UTF8: i32 = -2;
pub const QS_ERR_BUFFER_TOO_SMALL: i32 = -3;
pub const QS_ERR_INVALID_INPUT: i32 = -4;
pub const QS_ERR_CHECKSUM_MISMATCH: i32 = -5;
pub const QS_ERR_AUTH_FAILED: i32 = -6;
pub const QS_ERR_REJECTED: i32 = -7;
pub const QS_ERR_IO: i32 = -8;
pub const QS_ERR_TIMEOUT: i32 = -9;
pub const QS_ERR_PIN_REQUIRED: i32 = -10;
pub const QS_ERR_INVALID_PIN: i32 = -11;
pub const QS_ERR_BUSY_LOCKED: i32 = -12;
pub const QS_ERR_TLS_UNTRUSTED: i32 = -13;
pub const QS_ERR_CLOSED: i32 = -14;

pub const QS_PREEMPT_LAST_WINS: u8 = 0;
pub const QS_PREEMPT_FIRST_LOCKED: u8 = 1;

pub const QS_TRANSPORT_UDP: u32 = 1;
pub const QS_TRANSPORT_TCP_FALLBACK: u32 = 2;

pub(crate) fn shared_runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("quickscreen-core-rt")
            .build()
            .expect("failed to initialize quickscreen-core Tokio runtime")
    })
}

fn next_handle_id() -> usize {
    static NEXT_ID: AtomicUsize = AtomicUsize::new(1);
    NEXT_ID.fetch_add(1, Ordering::Relaxed)
}

fn receiver_registry() -> &'static RwLock<HashMap<usize, Arc<ReceiverEntry>>> {
    static REGISTRY: OnceLock<RwLock<HashMap<usize, Arc<ReceiverEntry>>>> = OnceLock::new();
    REGISTRY.get_or_init(|| RwLock::new(HashMap::new()))
}

fn sender_registry() -> &'static RwLock<HashMap<usize, Arc<SenderEntry>>> {
    static REGISTRY: OnceLock<RwLock<HashMap<usize, Arc<SenderEntry>>>> = OnceLock::new();
    REGISTRY.get_or_init(|| RwLock::new(HashMap::new()))
}

fn lookup_receiver(handle: *mut QsReceiverHandle) -> Result<Arc<ReceiverEntry>, i32> {
    if handle.is_null() {
        return Err(QS_ERR_NULL_ARG);
    }
    let key = handle as usize;
    let guard = receiver_registry().read().map_err(|_| QS_ERR_IO)?;
    guard.get(&key).cloned().ok_or(QS_ERR_CLOSED)
}

fn lookup_sender(handle: *mut QsSenderHandle) -> Result<Arc<SenderEntry>, i32> {
    if handle.is_null() {
        return Err(QS_ERR_NULL_ARG);
    }
    let key = handle as usize;
    let guard = sender_registry().read().map_err(|_| QS_ERR_IO)?;
    guard.get(&key).cloned().ok_or(QS_ERR_CLOSED)
}

fn cstr_to_str<'a>(ptr: *const c_char) -> Result<&'a str, i32> {
    if ptr.is_null() {
        return Err(QS_ERR_NULL_ARG);
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| QS_ERR_INVALID_UTF8)
}

fn optional_cstr(ptr: *const c_char) -> Result<Option<String>, i32> {
    if ptr.is_null() {
        return Ok(None);
    }
    let s = cstr_to_str(ptr)?;
    if s.is_empty() {
        Ok(None)
    } else {
        Ok(Some(s.to_string()))
    }
}

fn write_cstr_out(val: &str, out_buf: *mut c_char, out_buf_len: usize) -> i32 {
    if out_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let cstr = match CString::new(val) {
        Ok(c) => c,
        Err(_) => return QS_ERR_INVALID_INPUT,
    };
    let bytes = cstr.as_bytes_with_nul();
    if bytes.len() > out_buf_len {
        return QS_ERR_BUFFER_TOO_SMALL;
    }
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr() as *const c_char, out_buf, bytes.len());
    }
    QS_OK
}

fn write_fixed_cstr<const N: usize>(val: &str, dst: &mut [c_char; N]) {
    dst.fill(0);
    if N <= 1 {
        return;
    }
    let max_bytes = N - 1;
    let mut end = val.len().min(max_bytes);
    while end > 0 && !val.is_char_boundary(end) {
        end -= 1;
    }
    let bytes = &val.as_bytes()[..end];
    for (i, &b) in bytes.iter().enumerate() {
        dst[i] = if b == 0 { b'?' as c_char } else { b as c_char };
    }
    dst[bytes.len()] = 0;
}

fn alloc_bytes(data: Vec<u8>) -> (*mut u8, usize) {
    let boxed = data.into_boxed_slice();
    let len = boxed.len();
    let raw = Box::into_raw(boxed) as *mut u8;
    (raw, len)
}

fn cast_mode_str(mode: CastMode) -> &'static str {
    match mode {
        CastMode::Mirror => "mirror",
        CastMode::Extend => "extend",
        CastMode::AppWindow => "app_window",
    }
}

fn parse_cast_mode(mode_s: &str) -> Option<CastMode> {
    match mode_s {
        "mirror" => Some(CastMode::Mirror),
        "extend" => Some(CastMode::Extend),
        "app_window" | "window" => Some(CastMode::AppWindow),
        _ => None,
    }
}

fn serialize_receiver_event(ev: &ReceiverEvent) -> Option<String> {
    let val = match ev {
        ReceiverEvent::SessionConnected {
            session_id,
            client_name,
            selected_codec,
            mode,
            width,
            height,
            fps,
            audio_enabled,
        } => json!({
            "type": "session_started",
            "session_id": session_id,
            "client_name": client_name,
            "selected_codec": selected_codec,
            "mode": cast_mode_str(*mode),
            "width": width,
            "height": height,
            "fps": fps,
            "audio_enabled": audio_enabled,
        }),
        ReceiverEvent::TransportSelected {
            session_id,
            transport,
        } => json!({
            "type": "transport_selected",
            "session_id": session_id,
            "transport": match transport {
                TransportMode::Udp => "udp",
                TransportMode::TcpFallback => "tcp_fallback",
            },
        }),
        ReceiverEvent::SelectDisplay { session_id, id } => json!({
            "type": "select_display",
            "session_id": session_id,
            "id": id,
        }),
        ReceiverEvent::ModeSwitched {
            session_id,
            mode,
            width,
            height,
            fps,
        } => json!({
            "type": "mode_switched",
            "session_id": session_id,
            "mode": cast_mode_str(*mode),
            "width": width,
            "height": height,
            "fps": fps,
        }),
        ReceiverEvent::AudioToggled {
            session_id,
            enabled,
        } => json!({
            "type": "audio_changed",
            "session_id": session_id,
            "enabled": enabled,
        }),
        ReceiverEvent::ClientPreempted {
            displaced_client_name,
            new_client_name,
        } => json!({
            "type": "client_preempted",
            "displaced_client_name": displaced_client_name,
            "new_client_name": new_client_name,
        }),
        ReceiverEvent::ReconnectGraceStarted {
            session_id,
            grace_period_sec,
        } => json!({
            "type": "grace_started",
            "session_id": session_id,
            "grace_period_sec": grace_period_sec,
        }),
        ReceiverEvent::SessionResumed { session_id } => json!({
            "type": "session_resumed",
            "session_id": session_id,
        }),
        ReceiverEvent::SessionEnded { session_id, reason } => json!({
            "type": "session_ended",
            "session_id": session_id,
            "reason": reason,
        }),
        ReceiverEvent::VideoFrame(_) | ReceiverEvent::AudioFrame(_) => return None,
    };
    Some(val.to_string())
}

fn serialize_sender_event(ev: &SenderEvent) -> String {
    let val = match ev {
        SenderEvent::Preempted { by_client_name } => json!({
            "type": "preempted",
            "by_client_name": by_client_name,
        }),
        SenderEvent::TerminatedByHost { reason } => json!({
            "type": "terminated_by_host",
            "reason": reason,
        }),
        SenderEvent::ForceIdrRequested => json!({
            "type": "force_idr",
        }),
        SenderEvent::BitrateHint { target_kbps } => json!({
            "type": "bitrate_hint",
            "target_kbps": target_kbps,
        }),
        SenderEvent::Disconnected => json!({
            "type": "connection_lost",
        }),
    };
    val.to_string()
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsByteBuffer {
    pub data: *mut u8,
    pub len: usize,
}

impl Default for QsByteBuffer {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            len: 0,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsPacketBatch {
    pub packets: *mut QsByteBuffer,
    pub count: usize,
}

impl Default for QsPacketBatch {
    fn default() -> Self {
        Self {
            packets: ptr::null_mut(),
            count: 0,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsMediaFrame {
    pub pkt_type: u8,
    pub is_keyframe: u8,
    pub is_codec_config: u8,
    pub _reserved: u8,
    pub frame_id: u32,
    pub pts_ms: u32,
    pub data: *mut u8,
    pub data_len: usize,
}

impl Default for QsMediaFrame {
    fn default() -> Self {
        Self {
            pkt_type: 0,
            is_keyframe: 0,
            is_codec_config: 0,
            _reserved: 0,
            frame_id: 0,
            pts_ms: 0,
            data: ptr::null_mut(),
            data_len: 0,
        }
    }
}

impl QsMediaFrame {
    fn from_assembled(frame: AssembledFrame) -> Self {
        let (data, data_len) = alloc_bytes(frame.data);
        Self {
            pkt_type: frame.pkt_type as u8,
            is_keyframe: u8::from(frame.is_keyframe),
            is_codec_config: u8::from(frame.is_codec_config),
            _reserved: 0,
            frame_id: frame.frame_id,
            pts_ms: frame.pts_ms,
            data,
            data_len,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsAssembleResult {
    pub has_frame: u8,
    pub request_force_idr: u8,
    pub nack_count: u16,
    pub nack_seqs: [u16; MAX_NACK_SEQS],
    pub frame: QsMediaFrame,
}

impl Default for QsAssembleResult {
    fn default() -> Self {
        Self {
            has_frame: 0,
            request_force_idr: 0,
            nack_count: 0,
            nack_seqs: [0u16; MAX_NACK_SEQS],
            frame: QsMediaFrame::default(),
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsSenderConnectParams {
    pub host_ip: *const c_char,
    pub tcp_port: u16,
    pub _pad0: u16,
    pub client_id: *const c_char,
    pub client_name: *const c_char,
    pub desired_mode: *const c_char,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub audio_enabled: u8,
    pub force_tcp_fallback: u8,
    pub _pad1: u16,
    pub supported_codecs_csv: *const c_char,
    pub pin_or_null: *const c_char,
    pub expected_cert_sha256_or_null: *const c_char,
    pub connect_timeout_ms: u32,
}

impl Default for QsSenderConnectParams {
    fn default() -> Self {
        Self {
            host_ip: ptr::null(),
            tcp_port: 0,
            _pad0: 0,
            client_id: ptr::null(),
            client_name: ptr::null(),
            desired_mode: ptr::null(),
            width: 1920,
            height: 1080,
            fps: 60,
            audio_enabled: 1,
            force_tcp_fallback: 0,
            _pad1: 0,
            supported_codecs_csv: ptr::null(),
            pin_or_null: ptr::null(),
            expected_cert_sha256_or_null: ptr::null(),
            connect_timeout_ms: 5000,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct QsConnectResult {
    pub status: i32,
    pub transport_mode: u32,
    pub udp_media_port: u16,
    pub _pad0: u16,
    pub initial_bitrate_kbps: u32,
    pub grace_period_sec: u32,
    pub selected_codec: [c_char; 32],
    pub session_id: [c_char; 64],
    pub session_token: [c_char; 128],
    pub challenge_nonce: [c_char; 64],
    pub current_caster: [c_char; 128],
    pub server_cert_sha256: [c_char; 80],
}

impl Default for QsConnectResult {
    fn default() -> Self {
        Self {
            status: QS_ERR_IO,
            transport_mode: 0,
            udp_media_port: 0,
            _pad0: 0,
            initial_bitrate_kbps: 0,
            grace_period_sec: 0,
            selected_codec: [0; 32],
            session_id: [0; 64],
            session_token: [0; 128],
            challenge_nonce: [0; 64],
            current_caster: [0; 128],
            server_cert_sha256: [0; 80],
        }
    }
}

pub struct QsPacketizer {
    inner: Mutex<MediaPacketizer>,
}

pub struct QsAssembler {
    inner: Mutex<FrameAssembler>,
}

/// Opaque FFI marker type representing a registered receiver handle ID.
pub struct QsReceiverHandle {
    _private: [u8; 0],
}

/// Opaque FFI marker type representing a registered sender handle ID.
pub struct QsSenderHandle {
    _private: [u8; 0],
}

// A slow video consumer must never back up audio. Session boundaries and
// audio records are processed in the same broadcast order, even when the
// platform polls control and audio from separate threads.
#[derive(Default)]
struct AudioInbox {
    frames: Mutex<VecDeque<AssembledFrame>>,
    ready: tokio::sync::Notify,
}

impl AudioInbox {
    fn push(&self, frame: AssembledFrame) {
        let Ok(mut pending) = self.frames.lock() else { return };
        if pending.len() == 128 { pending.pop_front(); }
        pending.push_back(frame);
        drop(pending);
        self.ready.notify_one();
    }

    fn clear(&self) {
        if let Ok(mut pending) = self.frames.lock() { pending.clear(); }
    }

    async fn poll(&self, ms: u32, mut shutdown: watch::Receiver<bool>) -> Result<Option<AssembledFrame>, i32> {
        let deadline = tokio::time::Instant::now() + Duration::from_millis(u64::from(ms));
        loop {
            if *shutdown.borrow() { return Err(QS_ERR_CLOSED); }
            if let Some(frame) = self.frames.lock().map_err(|_| QS_ERR_CLOSED)?.pop_front() {
                return Ok(Some(frame));
            }
            if ms == 0 { return Ok(None); }
            tokio::select! {
                _ = shutdown.changed() => return Err(QS_ERR_CLOSED),
                _ = tokio::time::sleep_until(deadline) => return Ok(None),
                _ = self.ready.notified() => {}
            }
        }
    }
}

struct ReceiverEntry {
    cert_sha256: String,
    server: tokio::sync::RwLock<Option<ReceiverServer>>,
    video_rx: tokio::sync::Mutex<mpsc::Receiver<AssembledFrame>>,
    audio_rx: Arc<AudioInbox>,
    event_rx: tokio::sync::Mutex<mpsc::Receiver<String>>,
    media_pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    control_pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    shutdown_tx: watch::Sender<bool>,
}

struct SenderEntry {
    client: tokio::sync::RwLock<Option<SenderClient>>,
    event_rx: tokio::sync::Mutex<mpsc::Receiver<String>>,
    event_pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    shutdown_tx: watch::Sender<bool>,
}

fn register_sender(client: SenderClient) -> *mut QsSenderHandle {
    let mut events = client.subscribe_events();
    let (event_tx, event_rx) = mpsc::channel::<String>(128);
    let (shutdown_tx, _) = watch::channel(false);

    let event_pump_task = shared_runtime().spawn(async move {
        loop {
            match events.recv().await {
                Ok(ev) => {
                    let payload = serialize_sender_event(&ev);
                    if event_tx.send(payload).await.is_err() {
                        break;
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let entry = Arc::new(SenderEntry {
        client: tokio::sync::RwLock::new(Some(client)),
        event_rx: tokio::sync::Mutex::new(event_rx),
        event_pump_task: Mutex::new(Some(event_pump_task)),
        shutdown_tx,
    });

    let id = next_handle_id();
    if let Ok(mut reg) = sender_registry().write() {
        reg.insert(id, entry);
    }
    id as *mut QsSenderHandle
}

fn fill_connect_success(client: &SenderClient, out: &mut QsConnectResult) {
    out.status = QS_OK;
    out.transport_mode = match client.transport_mode() {
        TransportMode::Udp => QS_TRANSPORT_UDP,
        TransportMode::TcpFallback => QS_TRANSPORT_TCP_FALLBACK,
    };
    out.udp_media_port = client.welcome().udp_media_port;
    out.initial_bitrate_kbps = client.welcome().initial_bitrate_kbps;
    out.grace_period_sec = client.welcome().grace_period_sec;
    write_fixed_cstr(&client.welcome().selected_codec, &mut out.selected_codec);
    write_fixed_cstr(&client.welcome().session_id, &mut out.session_id);
    write_fixed_cstr(&client.welcome().session_token, &mut out.session_token);
    write_fixed_cstr(client.server_cert_sha256(), &mut out.server_cert_sha256);
}

fn fill_connect_error(err: SessionError, out: &mut QsConnectResult) {
    match err {
        SessionError::PinRequired {
            challenge_nonce,
            server_cert_sha256,
        } => {
            out.status = QS_ERR_PIN_REQUIRED;
            write_fixed_cstr(&challenge_nonce, &mut out.challenge_nonce);
            write_fixed_cstr(&server_cert_sha256, &mut out.server_cert_sha256);
        }
        SessionError::InvalidPinFormat => {
            out.status = QS_ERR_INVALID_PIN;
        }
        SessionError::Rejected {
            code,
            current_caster,
            server_cert_sha256,
            ..
        } => {
            out.status = match code.as_str() {
                "INVALID_PIN" => QS_ERR_INVALID_PIN,
                "BUSY_LOCKED" => QS_ERR_BUSY_LOCKED,
                "AUTH_REQUIRED" => QS_ERR_PIN_REQUIRED,
                "INVALID_SESSION" => QS_ERR_AUTH_FAILED,
                _ => QS_ERR_REJECTED,
            };
            if let Some(caster) = current_caster {
                write_fixed_cstr(&caster, &mut out.current_caster);
            }
            write_fixed_cstr(&server_cert_sha256, &mut out.server_cert_sha256);
        }
        SessionError::TlsUntrusted { server_cert_sha256 } => {
            out.status = QS_ERR_TLS_UNTRUSTED;
            write_fixed_cstr(&server_cert_sha256, &mut out.server_cert_sha256);
        }
        SessionError::Timeout => {
            out.status = QS_ERR_TIMEOUT;
        }
        SessionError::Io(_) | SessionError::Tls(_) | SessionError::Closed => {
            out.status = QS_ERR_IO;
        }
        _ => {
            out.status = QS_ERR_IO;
        }
    }
}

/// Frees a byte buffer previously allocated by `quickscreen-core` FFI functions.
///
/// # Safety
/// `ptr` must either be null or have been returned by `quickscreen-core` with the exact matching
/// `len`, and must not be freed more than once or accessed after this call.
#[no_mangle]
pub unsafe extern "C" fn qs_bytes_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        let slice = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice));
    }
}

/// Frees a packet batch previously populated by `qs_packetizer_packetize_video` or
/// `qs_packetizer_packetize_audio`.
///
/// # Safety
/// `batch` must contain pointers originally allocated by `quickscreen-core` and must not be
/// freed more than once or used after this call.
#[no_mangle]
pub unsafe extern "C" fn qs_packet_batch_free(batch: QsPacketBatch) {
    if !batch.packets.is_null() {
        let slice = ptr::slice_from_raw_parts_mut(batch.packets, batch.count);
        let boxed = Box::from_raw(slice);
        for buf in boxed.iter() {
            qs_bytes_free(buf.data, buf.len);
        }
    }
}

/// Encodes an IPv4 address and TCP port into a 6-character Crockford Base32 Quick-Connect Code.
///
/// # Safety
/// `ipv4_str` must be a valid NUL-terminated UTF-8 string. `out_buf` must point to a writable
/// buffer of at least `out_buf_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_quick_code_encode(
    ipv4_str: *const c_char,
    port: u16,
    out_buf: *mut c_char,
    out_buf_len: usize,
) -> i32 {
    let ip_s = match cstr_to_str(ipv4_str) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let ip: Ipv4Addr = match ip_s.parse() {
        Ok(ip) => ip,
        Err(_) => return QS_ERR_INVALID_INPUT,
    };
    match encode_quick_code(ip, port) {
        Ok(code) => write_cstr_out(&code, out_buf, out_buf_len),
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Decodes a Quick-Connect Code into an IPv4 string and TCP port.
///
/// # Safety
/// `code_str` must be a valid NUL-terminated UTF-8 string. `out_ip_buf` must be writable for
/// `out_ip_buf_len` bytes, and `out_port` must point to a valid writable `u16`.
#[no_mangle]
pub unsafe extern "C" fn qs_quick_code_decode(
    code_str: *const c_char,
    out_ip_buf: *mut c_char,
    out_ip_buf_len: usize,
    out_port: *mut u16,
) -> i32 {
    if out_port.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let code = match cstr_to_str(code_str) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    match decode_quick_code(code) {
        Ok(sock) => {
            let rc = write_cstr_out(&sock.ip().to_string(), out_ip_buf, out_ip_buf_len);
            if rc == QS_OK {
                *out_port = sock.port();
            }
            rc
        }
        Err(QuickCodeError::ChecksumMismatch) => QS_ERR_CHECKSUM_MISMATCH,
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Parses either a Quick-Connect Code or a direct `IP` / `IP:Port` string into an IPv4 address and port.
///
/// # Safety
/// `input_str` must be a valid NUL-terminated UTF-8 string. `out_ip_buf` must be writable for
/// `out_ip_buf_len` bytes, and `out_port` must point to a valid writable `u16`.
#[no_mangle]
pub unsafe extern "C" fn qs_parse_connect_target(
    input_str: *const c_char,
    out_ip_buf: *mut c_char,
    out_ip_buf_len: usize,
    out_port: *mut u16,
) -> i32 {
    if out_port.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let input = match cstr_to_str(input_str) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    match parse_connect_target(input) {
        Ok(sock) => {
            let rc = write_cstr_out(&sock.ip().to_string(), out_ip_buf, out_ip_buf_len);
            if rc == QS_OK {
                *out_port = sock.port();
            }
            rc
        }
        Err(QuickCodeError::ChecksumMismatch) => QS_ERR_CHECKSUM_MISMATCH,
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Computes the lowercase hex HMAC-SHA256 authentication tag for a 4-digit PIN and server nonce.
///
/// # Safety
/// `nonce` and `pin` must be valid NUL-terminated UTF-8 strings. `out_hex_buf` must be writable
/// for at least `out_hex_buf_len` bytes (recommended >= 65 bytes).
#[no_mangle]
pub unsafe extern "C" fn qs_compute_pin_hmac(
    nonce: *const c_char,
    pin: *const c_char,
    out_hex_buf: *mut c_char,
    out_hex_buf_len: usize,
) -> i32 {
    let nonce_s = match cstr_to_str(nonce) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let pin_s = match cstr_to_str(pin) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    match compute_pin_hmac(nonce_s, pin_s) {
        Ok(mac) => write_cstr_out(&mac, out_hex_buf, out_hex_buf_len),
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Verifies a hex HMAC-SHA256 PIN response in constant time (`1` = valid, `0` = invalid, `< 0` = error).
///
/// # Safety
/// `nonce`, `expected_pin`, and `provided_hmac_hex` must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn qs_verify_pin_hmac(
    nonce: *const c_char,
    expected_pin: *const c_char,
    provided_hmac_hex: *const c_char,
) -> i32 {
    let nonce_s = match cstr_to_str(nonce) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let pin_s = match cstr_to_str(expected_pin) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let mac_s = match cstr_to_str(provided_hmac_hex) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    i32::from(verify_pin_hmac(nonce_s, pin_s, mac_s))
}

#[no_mangle]
pub extern "C" fn qs_packetizer_new() -> *mut QsPacketizer {
    Box::into_raw(Box::new(QsPacketizer {
        inner: Mutex::new(MediaPacketizer::new()),
    }))
}

/// Frees a `QsPacketizer` instance allocated by `qs_packetizer_new`.
///
/// # Safety
/// `packetizer` must either be null or a valid pointer returned by `qs_packetizer_new`, with no
/// concurrent calls active and not freed more than once.
#[no_mangle]
pub unsafe extern "C" fn qs_packetizer_free(packetizer: *mut QsPacketizer) {
    if !packetizer.is_null() {
        drop(Box::from_raw(packetizer));
    }
}

fn fill_packet_batch(packets: Vec<Vec<u8>>, out_batch: *mut QsPacketBatch) -> i32 {
    let bufs: Vec<QsByteBuffer> = packets
        .into_iter()
        .map(|pkt| {
            let (data, len) = alloc_bytes(pkt);
            QsByteBuffer { data, len }
        })
        .collect();
    let boxed = bufs.into_boxed_slice();
    let count = boxed.len();
    let ptr = Box::into_raw(boxed) as *mut QsByteBuffer;
    unsafe {
        *out_batch = QsPacketBatch {
            packets: ptr,
            count,
        };
    }
    QS_OK
}

/// Fragments an encoded video frame into QuickScreen media packets (`<= 1200B` payload each).
///
/// # Safety
/// `packetizer` must be a valid pointer from `qs_packetizer_new`, `payload` must be readable for
/// `payload_len` bytes, and `out_batch` must point to writable `QsPacketBatch` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_packetizer_packetize_video(
    packetizer: *mut QsPacketizer,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    payload: *const u8,
    payload_len: usize,
    out_batch: *mut QsPacketBatch,
) -> i32 {
    if packetizer.is_null() || payload.is_null() || out_batch.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let slice = std::slice::from_raw_parts(payload, payload_len);
    let mut guard = match (*packetizer).inner.lock() {
        Ok(g) => g,
        Err(_) => return QS_ERR_IO,
    };
    match guard.packetize_video(
        frame_id,
        pts_ms,
        is_keyframe != 0,
        is_codec_config != 0,
        slice,
    ) {
        Ok(packets) => fill_packet_batch(packets, out_batch),
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Fragments an audio frame into QuickScreen media packets (`<= 1200B` payload each).
///
/// # Safety
/// `packetizer` must be a valid pointer from `qs_packetizer_new`, `payload` must be readable for
/// `payload_len` bytes, and `out_batch` must point to writable `QsPacketBatch` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_packetizer_packetize_audio(
    packetizer: *mut QsPacketizer,
    frame_id: u32,
    pts_ms: u32,
    payload: *const u8,
    payload_len: usize,
    out_batch: *mut QsPacketBatch,
) -> i32 {
    if packetizer.is_null() || payload.is_null() || out_batch.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let slice = std::slice::from_raw_parts(payload, payload_len);
    let mut guard = match (*packetizer).inner.lock() {
        Ok(g) => g,
        Err(_) => return QS_ERR_IO,
    };
    match guard.packetize_audio(frame_id, pts_ms, slice) {
        Ok(packets) => fill_packet_batch(packets, out_batch),
        Err(_) => QS_ERR_INVALID_INPUT,
    }
}

/// Looks up a cached packet by sequence number in the packetizer's 256-packet retransmit ring.
///
/// # Safety
/// `packetizer` must be a valid pointer from `qs_packetizer_new`, and `out_packet` must point
/// to writable `QsByteBuffer` memory. Free the returned buffer via `qs_bytes_free`.
#[no_mangle]
pub unsafe extern "C" fn qs_packetizer_get_retransmit(
    packetizer: *mut QsPacketizer,
    seq_num: u16,
    out_packet: *mut QsByteBuffer,
) -> i32 {
    if packetizer.is_null() || out_packet.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let guard = match (*packetizer).inner.lock() {
        Ok(g) => g,
        Err(_) => return QS_ERR_IO,
    };
    match guard.get_retransmit(seq_num) {
        Some(pkt) => {
            let (data, len) = alloc_bytes(pkt.to_vec());
            *out_packet = QsByteBuffer { data, len };
            QS_OK
        }
        None => QS_ERR_INVALID_INPUT,
    }
}

#[no_mangle]
pub extern "C" fn qs_assembler_new() -> *mut QsAssembler {
    Box::into_raw(Box::new(QsAssembler {
        inner: Mutex::new(FrameAssembler::new()),
    }))
}

/// Frees a `QsAssembler` instance allocated by `qs_assembler_new`.
///
/// # Safety
/// `assembler` must either be null or a valid pointer returned by `qs_assembler_new`, with no
/// concurrent calls active and not freed more than once.
#[no_mangle]
pub unsafe extern "C" fn qs_assembler_free(assembler: *mut QsAssembler) {
    if !assembler.is_null() {
        drop(Box::from_raw(assembler));
    }
}

/// Pushes a single raw QuickScreen media packet into the frame assembler.
///
/// # Safety
/// `assembler` must be a valid pointer from `qs_assembler_new`, `packet` must be readable for
/// `packet_len` bytes, and `out_result` must point to writable `QsAssembleResult` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_assembler_push_packet(
    assembler: *mut QsAssembler,
    packet: *const u8,
    packet_len: usize,
    out_result: *mut QsAssembleResult,
) -> i32 {
    if assembler.is_null() || packet.is_null() || out_result.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let slice = std::slice::from_raw_parts(packet, packet_len);
    let mut guard = match (*assembler).inner.lock() {
        Ok(g) => g,
        Err(_) => return QS_ERR_IO,
    };
    let out = match guard.push_packet(slice) {
        Ok(o) => o,
        Err(_) => return QS_ERR_INVALID_INPUT,
    };

    let mut res = QsAssembleResult {
        request_force_idr: u8::from(out.request_force_idr),
        ..QsAssembleResult::default()
    };
    let count = out.nack_seqs.len().min(MAX_NACK_SEQS);
    res.nack_count = count as u16;
    res.nack_seqs[..count].copy_from_slice(&out.nack_seqs[..count]);

    if let Some(frame) = out.frame {
        res.has_frame = 1;
        res.frame = QsMediaFrame::from_assembled(frame);
    }
    *out_result = res;
    QS_OK
}

/// Starts a QuickScreen Direct TLS 1.3 receiver with an auto-generated ephemeral ECDSA P-256 identity.
///
/// # Safety
/// `bind_ip` must be a valid NUL-terminated UTF-8 IP string. `pin_or_null` may be null or a valid
/// NUL-terminated UTF-8 string. `out_tcp_port` and `out_udp_port` may be null or valid writable `u16` pointers.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_start(
    bind_ip: *const c_char,
    tcp_port: u16,
    udp_port: u16,
    pin_or_null: *const c_char,
    preemption_policy: u8,
    out_tcp_port: *mut u16,
    out_udp_port: *mut u16,
) -> *mut QsReceiverHandle {
    qs_receiver_start_with_tls(
        bind_ip,
        tcp_port,
        udp_port,
        pin_or_null,
        preemption_policy,
        ptr::null(),
        ptr::null(),
        out_tcp_port,
        out_udp_port,
    )
}

/// Starts a QuickScreen Direct TLS 1.3 receiver, optionally persisting/loading its ECDSA P-256
/// certificate and private key PEM files at `cert_pem_path_or_null` and `key_pem_path_or_null`.
///
/// # Safety
/// `bind_ip` must be a valid NUL-terminated UTF-8 IP string. Optional string pointers may be null
/// or valid NUL-terminated UTF-8 strings. `out_tcp_port` and `out_udp_port` may be null or valid
/// writable `u16` pointers.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_start_with_tls(
    bind_ip: *const c_char,
    tcp_port: u16,
    udp_port: u16,
    pin_or_null: *const c_char,
    preemption_policy: u8,
    cert_pem_path_or_null: *const c_char,
    key_pem_path_or_null: *const c_char,
    out_tcp_port: *mut u16,
    out_udp_port: *mut u16,
) -> *mut QsReceiverHandle {
    let ip_s = match cstr_to_str(bind_ip) {
        Ok(s) => s,
        Err(_) => return ptr::null_mut(),
    };
    let ip: IpAddr = match ip_s.parse() {
        Ok(ip) => ip,
        Err(_) => return ptr::null_mut(),
    };
    let pin = match optional_cstr(pin_or_null) {
        Ok(p) => p,
        Err(_) => return ptr::null_mut(),
    };
    if let Some(ref p) = pin {
        if validate_pin_format(p).is_err() {
            return ptr::null_mut();
        }
    }
    let cert_path = match optional_cstr(cert_pem_path_or_null) {
        Ok(p) => p,
        Err(_) => return ptr::null_mut(),
    };
    let key_path = match optional_cstr(key_pem_path_or_null) {
        Ok(p) => p,
        Err(_) => return ptr::null_mut(),
    };

    let tls_identity = match (cert_path, key_path) {
        (Some(cp), Some(kp)) => {
            match DeviceTlsIdentity::load_or_generate(Path::new(&cp), Path::new(&kp)) {
                Ok(id) => Some(id),
                Err(_) => return ptr::null_mut(),
            }
        }
        _ => None,
    };

    let policy = match preemption_policy {
        QS_PREEMPT_FIRST_LOCKED => PreemptionPolicy::FirstLocked,
        _ => PreemptionPolicy::LastWins,
    };

    let cfg = ReceiverConfig {
        tcp_bind: SocketAddr::new(ip, tcp_port),
        udp_bind: SocketAddr::new(ip, udp_port),
        pin,
        preemption_policy: policy,
        tls_identity,
        ..ReceiverConfig::default()
    };

    let rt = shared_runtime();
    let server = match rt.block_on(ReceiverServer::start(cfg)) {
        Ok(s) => s,
        Err(_) => return ptr::null_mut(),
    };

    if !out_tcp_port.is_null() {
        *out_tcp_port = server.tcp_addr().port();
    }
    if !out_udp_port.is_null() {
        *out_udp_port = server.udp_addr().port();
    }

    let cert_sha256 = server.cert_sha256().to_string();
    let mut media_events = server.subscribe_events();
    let mut control_events = server.subscribe_control_events();
    let (video_tx, video_rx) = mpsc::channel(128);
    let audio_rx = Arc::new(AudioInbox::default());
    let audio_tx = Arc::clone(&audio_rx);
    let (event_tx, event_rx) = mpsc::channel(256);
    let (shutdown_tx, _) = watch::channel(false);

    let media_pump_task = rt.spawn(async move {
        let mut audio_enabled = false;
        loop {
            match media_events.recv().await {
                Ok(ReceiverEvent::VideoFrame(f)) => {
                    let _ = video_tx.try_send(f);
                }
                Ok(ReceiverEvent::AudioFrame(f)) if audio_enabled => audio_tx.push(f),
                Ok(ReceiverEvent::SessionConnected { audio_enabled: enabled, .. })
                | Ok(ReceiverEvent::AudioToggled { enabled, .. }) => {
                    audio_tx.clear();
                    audio_enabled = enabled;
                }
                Ok(ReceiverEvent::SessionEnded { .. } | ReceiverEvent::ClientPreempted { .. }) => {
                    audio_enabled = false;
                    audio_tx.clear();
                }
                Ok(ReceiverEvent::ReconnectGraceStarted { .. } | ReceiverEvent::SessionResumed { .. })
                | Err(broadcast::error::RecvError::Lagged(_)) => audio_tx.clear(),
                Ok(_) => {}
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let control_pump_task = rt.spawn(async move {
        loop {
            match control_events.recv().await {
                Ok(ev) => {
                    if let Some(json_str) = serialize_receiver_event(&ev) {
                        if event_tx.send(json_str).await.is_err() {
                            break;
                        }
                    }
                }
                Err(broadcast::error::RecvError::Lagged(_)) => continue,
                Err(broadcast::error::RecvError::Closed) => break,
            }
        }
    });

    let entry = Arc::new(ReceiverEntry {
        cert_sha256,
        server: tokio::sync::RwLock::new(Some(server)),
        video_rx: tokio::sync::Mutex::new(video_rx),
        audio_rx,
        event_rx: tokio::sync::Mutex::new(event_rx),
        media_pump_task: Mutex::new(Some(media_pump_task)),
        control_pump_task: Mutex::new(Some(control_pump_task)),
        shutdown_tx,
    });

    let id = next_handle_id();
    if let Ok(mut reg) = receiver_registry().write() {
        reg.insert(id, entry);
    }
    id as *mut QsReceiverHandle
}

/// Copies the receiver's lowercase 64-character hex TLS certificate SHA-256 fingerprint into `out_buf`.
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (safe if already stopped: returns
/// `QS_ERR_CLOSED`). `out_buf` must be writable for `buf_len` bytes (recommended >= 65).
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_get_cert_sha256(
    handle: *mut QsReceiverHandle,
    out_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if out_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    write_cstr_out(&entry.cert_sha256, out_buf, buf_len)
}

/// Copies the active receiver session diagnostics JSON into `out_json_buf` (`1` = written, `0` = no active session, `< 0` = error).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*`, and `out_json_buf` must be writable
/// for at least `buf_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_get_stats_json(
    handle: *mut QsReceiverHandle,
    out_json_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if out_json_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let stats_opt = shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return Err(QS_ERR_CLOSED);
        };
        Ok(server.session_stats().await)
    });
    let stats = match stats_opt {
        Ok(Some(s)) => s,
        Ok(None) => return 0,
        Err(rc) => return rc,
    };
    let Ok(json_str) = serde_json::to_string(&stats) else {
        return QS_ERR_IO;
    };
    let rc = write_cstr_out(&json_str, out_json_buf, buf_len);
    if rc == QS_OK {
        1
    } else {
        rc
    }
}

/// Polls the next receiver lifecycle JSON event (`1` = written, `0` = timeout, `< 0` = error/closed).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (concurrent `qs_receiver_stop` is
/// memory-safe and wakes this call immediately with `QS_ERR_CLOSED`). `out_json_buf` must be
/// writable for `buf_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_poll_event(
    handle: *mut QsReceiverHandle,
    timeout_ms: u32,
    out_json_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if out_json_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let mut shutdown_rx = entry.shutdown_tx.subscribe();
    let res = shared_runtime().block_on(async {
        let mut rx = entry.event_rx.lock().await;
        if let Ok(json_str) = rx.try_recv() {
            return Ok(Some(json_str));
        }
        if *shutdown_rx.borrow() {
            return Err(QS_ERR_CLOSED);
        }
        tokio::select! {
            _ = async {
                while shutdown_rx.changed().await.is_ok() {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
            } => Err(QS_ERR_CLOSED),
            res = tokio::time::timeout(Duration::from_millis(u64::from(timeout_ms)), rx.recv()) => {
                match res {
                    Ok(Some(json_str)) => Ok(Some(json_str)),
                    Ok(None) => Err(QS_ERR_CLOSED),
                    Err(_) => Ok(None),
                }
            }
        }
    });

    match res {
        Ok(Some(json_str)) => {
            let rc = write_cstr_out(&json_str, out_json_buf, buf_len);
            if rc == QS_OK {
                1
            } else {
                rc
            }
        }
        Ok(None) => 0,
        Err(rc) => rc,
    }
}

/// Polls the next assembled video frame (`1` = written, `0` = timeout, `< 0` = error/closed).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (concurrent `qs_receiver_stop` is
/// memory-safe). `out_frame` must point to writable `QsMediaFrame` memory; free `out_frame.data`
/// via `qs_bytes_free` when return value is `1`.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_poll_video_frame(
    handle: *mut QsReceiverHandle,
    timeout_ms: u32,
    out_frame: *mut QsMediaFrame,
) -> i32 {
    if out_frame.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let mut shutdown_rx = entry.shutdown_tx.subscribe();
    let res = shared_runtime().block_on(async {
        let mut rx = entry.video_rx.lock().await;
        if let Ok(frame) = rx.try_recv() {
            return Ok(Some(frame));
        }
        if *shutdown_rx.borrow() {
            return Err(QS_ERR_CLOSED);
        }
        tokio::select! {
            _ = async {
                while shutdown_rx.changed().await.is_ok() {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
            } => Err(QS_ERR_CLOSED),
            res = tokio::time::timeout(Duration::from_millis(u64::from(timeout_ms)), rx.recv()) => {
                match res {
                    Ok(Some(frame)) => Ok(Some(frame)),
                    Ok(None) => Err(QS_ERR_CLOSED),
                    Err(_) => Ok(None),
                }
            }
        }
    });
    match res {
        Ok(Some(frame)) => {
            *out_frame = QsMediaFrame::from_assembled(frame);
            1
        }
        Ok(None) => 0,
        Err(rc) => rc,
    }
}

/// Polls the next assembled audio frame (`1` = written, `0` = timeout, `< 0` = error/closed).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (concurrent `qs_receiver_stop` is
/// memory-safe). `out_frame` must point to writable `QsMediaFrame` memory; free `out_frame.data`
/// via `qs_bytes_free` when return value is `1`.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_poll_audio_frame(
    handle: *mut QsReceiverHandle,
    timeout_ms: u32,
    out_frame: *mut QsMediaFrame,
) -> i32 {
    if out_frame.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let res = shared_runtime().block_on(entry.audio_rx.poll(timeout_ms, entry.shutdown_tx.subscribe()));
    match res {
        Ok(Some(frame)) => {
            *out_frame = QsMediaFrame::from_assembled(frame);
            1
        }
        Ok(None) => 0,
        Err(rc) => rc,
    }
}

/// Live-updates the receiver's PIN and preemption policy without restarting its sockets.
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*`. `pin_or_null` may be null (or
/// empty string) to disable PIN protection, or a valid NUL-terminated 4-digit ASCII PIN string.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_update_policy(
    handle: *mut QsReceiverHandle,
    pin_or_null: *const c_char,
    preemption_policy: u8,
) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let pin = match optional_cstr(pin_or_null) {
        Ok(p) => p,
        Err(rc) => return rc,
    };
    if let Some(ref p) = pin {
        if validate_pin_format(p).is_err() {
            return QS_ERR_INVALID_INPUT;
        }
    }
    let policy = match preemption_policy {
        QS_PREEMPT_FIRST_LOCKED => PreemptionPolicy::FirstLocked,
        _ => PreemptionPolicy::LastWins,
    };

    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        server.update_policy(pin, policy).await;
        QS_OK
    })
}

/// Publish the current target and the authorized display IDs to the Direct peer.
/// # Safety
/// Pass a receiver handle and NUL-terminated UTF-8 JSON.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_set_display_state(
    handle: *mut QsReceiverHandle,
    state_json: *const c_char,
) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let raw = match cstr_to_str(state_json) {
        Ok(value) => value,
        Err(rc) => return rc,
    };
    if raw.len() > 16_384 {
        return QS_ERR_INVALID_INPUT;
    }
    let Ok(state) = serde_json::from_str(raw) else {
        return QS_ERR_INVALID_INPUT;
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else { return QS_ERR_CLOSED };
        if server.set_display_state(state).await { QS_OK } else { QS_ERR_INVALID_INPUT }
    })
}

/// Returns 1 if a negotiated snapshot is available, 0 for legacy receivers.
/// # Safety
/// Pass a sender handle and a writable output buffer of buf_len bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_display_state_json(
    handle: *mut QsSenderHandle,
    out_json_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if out_json_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let state = shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        guard.as_ref().map(SenderClient::display_state)
    });
    let Some(state) = state else { return QS_ERR_CLOSED };
    let Some(state) = state else { return 0 };
    let Ok(raw) = serde_json::to_string(&state) else { return QS_ERR_IO };
    let result = write_cstr_out(&raw, out_json_buf, buf_len);
    if result == QS_OK { 1 } else { result }
}

/// Queue a target selection. The receiver's next snapshot confirms the change.
/// # Safety
/// Pass a sender handle and a NUL-terminated UTF-8 ID.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_select_display(
    handle: *mut QsSenderHandle,
    id: *const c_char,
) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let id = match cstr_to_str(id) {
        Ok(value) => value,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else { return QS_ERR_CLOSED };
        match client.select_display(id).await {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(_) => QS_ERR_INVALID_INPUT,
        }
    })
}

/// Live-updates the receiver's supported video codecs without restarting its sockets.
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*`. `codecs_csv` must be a non-null,
/// valid NUL-terminated UTF-8 comma-separated codec list (e.g. `"h264"` or `"h265,h264"`).
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_set_supported_codecs(
    handle: *mut QsReceiverHandle,
    codecs_csv: *const c_char,
) -> i32 {
    if codecs_csv.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let csv = match cstr_to_str(codecs_csv) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let mut parsed = Vec::new();
    for token in csv.split(',') {
        let normalized = token.trim().to_ascii_lowercase();
        if !normalized.is_empty() && !parsed.contains(&normalized) {
            parsed.push(normalized);
        }
    }
    if parsed.is_empty() {
        return QS_ERR_INVALID_INPUT;
    }

    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        server.set_supported_codecs(parsed).await;
        QS_OK
    })
}

/// Marks or clears an external active caster (e.g. AirPlay) for pre-WELCOME `FirstLocked` admission.
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*`. `caster_name_or_null` may be null
/// (or empty string) to clear external busy state, or a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_set_external_busy(
    handle: *mut QsReceiverHandle,
    caster_name_or_null: *const c_char,
) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let caster_name = match optional_cstr(caster_name_or_null) {
        Ok(v) => v,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        server.set_external_busy(caster_name).await;
        QS_OK
    })
}

/// Preempts any active or grace-period Direct session on behalf of another caster (e.g. AirPlay),
/// sending `PREEMPTED` to the sender and emitting `session_ended` (`"preempted_by_airplay"`).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*`. `by_client_name` must be a valid
/// NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_preempt_active(
    handle: *mut QsReceiverHandle,
    by_client_name: *const c_char,
) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let by_name = match cstr_to_str(by_client_name) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        server.preempt_active(by_name).await;
        QS_OK
    })
}

/// Force-disconnects any active or grace-period session on the receiver and clears its resume token.
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (thread-safe with concurrent calls).
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_force_disconnect(handle: *mut QsReceiverHandle) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        server.force_disconnect("admin_disconnect").await;
        QS_OK
    })
}

/// Sends a `FORCE_IDR` keyframe request to the active sender (e.g., when a TV Surface becomes ready).
///
/// # Safety
/// `handle` must be a receiver handle from `qs_receiver_start*` (thread-safe with concurrent calls).
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_request_keyframe(handle: *mut QsReceiverHandle) -> i32 {
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        if server.request_keyframe().await {
            QS_OK
        } else {
            QS_ERR_IO
        }
    })
}

/// Publish numeric timing for the matching QuickScreen Direct session only.
///
/// # Safety
/// Both strings must be valid NUL-terminated C strings for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_update_decoder_sample(
    handle: *mut QsReceiverHandle,
    session_id: *const c_char,
    json: *const c_char,
) -> i32 {
    let Ok(sid) = cstr_to_str(session_id) else {
        return QS_ERR_INVALID_INPUT;
    };
    let Ok(raw) = cstr_to_str(json) else {
        return QS_ERR_INVALID_INPUT;
    };
    let Ok(sample) = serde_json::from_str(raw) else {
        return QS_ERR_INVALID_INPUT;
    };
    let entry = match lookup_receiver(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.server.read().await;
        let Some(server) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        if server.update_decoder_sample(sid, sample).await {
            QS_OK
        } else {
            QS_ERR_CLOSED
        }
    })
}

/// Stops and unregisters a receiver handle, waking any concurrent pollers cleanly without UAF.
///
/// # Safety
/// `handle` may be null, an active handle from `qs_receiver_start*`, or an already-stopped handle
/// (double-stop is a safe no-op).
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_stop(handle: *mut QsReceiverHandle) {
    if handle.is_null() {
        return;
    }
    let key = handle as usize;
    let entry = receiver_registry()
        .write()
        .ok()
        .and_then(|mut reg| reg.remove(&key));
    let Some(entry) = entry else {
        return;
    };

    let _ = entry.shutdown_tx.send(true);
    if let Ok(mut task) = entry.media_pump_task.lock() {
        if let Some(t) = task.take() {
            t.abort();
        }
    }
    if let Ok(mut task) = entry.control_pump_task.lock() {
        if let Some(t) = task.take() {
            t.abort();
        }
    }
    shared_runtime().block_on(async {
        let srv = {
            let mut guard = entry.server.write().await;
            guard.take()
        };
        if let Some(srv) = srv {
            srv.shutdown().await;
        }
    });
}

/// Connects to a QuickScreen Direct TLS 1.3 receiver with full handshake parameters and structured
/// `QsConnectResult` diagnostics (distinct status codes, `challenge_nonce`, `current_caster`,
/// negotiated `selected_codec`, and `server_cert_sha256`).
///
/// # Safety
/// `params` must point to a valid readable `QsSenderConnectParams` with valid NUL-terminated
/// strings for non-null string fields. `out_result` may be null or point to writable `QsConnectResult` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_connect_ex(
    params: *const QsSenderConnectParams,
    out_result: *mut QsConnectResult,
) -> *mut QsSenderHandle {
    let mut result = QsConnectResult::default();

    let Some(p) = params.as_ref() else {
        result.status = QS_ERR_NULL_ARG;
        if !out_result.is_null() {
            *out_result = result;
        }
        return ptr::null_mut();
    };

    let host_s = match cstr_to_str(p.host_ip) {
        Ok(s) => s,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let ip: IpAddr = match host_s.parse() {
        Ok(ip) => ip,
        Err(_) => {
            result.status = QS_ERR_INVALID_INPUT;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let client_name = match cstr_to_str(p.client_name) {
        Ok(s) => s.to_string(),
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let client_id = match optional_cstr(p.client_id) {
        Ok(Some(s)) => s,
        Ok(None) => SenderConfig::default().client_id,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let desired_mode = match optional_cstr(p.desired_mode) {
        Ok(Some(s)) => match parse_cast_mode(&s) {
            Some(m) => m,
            None => {
                result.status = QS_ERR_INVALID_INPUT;
                if !out_result.is_null() {
                    *out_result = result;
                }
                return ptr::null_mut();
            }
        },
        Ok(None) => CastMode::Extend,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let supported_codecs = match optional_cstr(p.supported_codecs_csv) {
        Ok(Some(csv)) => {
            let parsed: Vec<String> = csv
                .split(',')
                .map(|c| c.trim().to_ascii_lowercase())
                .filter(|c| !c.is_empty())
                .collect();
            if parsed.is_empty() {
                vec!["h265".into(), "h264".into()]
            } else {
                parsed
            }
        }
        Ok(None) => vec!["h265".into(), "h264".into()],
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let pin = match optional_cstr(p.pin_or_null) {
        Ok(v) => v,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let expected_server_cert_sha256 = match optional_cstr(p.expected_cert_sha256_or_null) {
        Ok(v) => v,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };

    let cfg = SenderConfig {
        client_id,
        client_name,
        supported_codecs,
        desired_mode,
        width: if p.width == 0 { 1920 } else { p.width },
        height: if p.height == 0 { 1080 } else { p.height },
        fps: if p.fps == 0 { 60 } else { p.fps },
        audio_enabled: p.audio_enabled != 0,
        pin,
        force_tcp_fallback: p.force_tcp_fallback != 0,
        expected_server_cert_sha256,
        connect_timeout: if p.connect_timeout_ms == 0 {
            Duration::from_secs(5)
        } else {
            Duration::from_millis(u64::from(p.connect_timeout_ms))
        },
        ..SenderConfig::default()
    };

    match shared_runtime().block_on(SenderClient::connect(SocketAddr::new(ip, p.tcp_port), cfg)) {
        Ok(client) => {
            fill_connect_success(&client, &mut result);
            if !out_result.is_null() {
                *out_result = result;
            }
            register_sender(client)
        }
        Err(err) => {
            fill_connect_error(err, &mut result);
            if !out_result.is_null() {
                *out_result = result;
            }
            ptr::null_mut()
        }
    }
}

/// Legacy simplified sender connect wrapper (delegates to `qs_sender_connect_ex` with default
/// 1080p60 extend parameters and no TOFU certificate pin).
///
/// # Safety
/// `host_ip` and `client_name` must be valid NUL-terminated UTF-8 strings. `pin_or_null` may be
/// null or a valid NUL-terminated UTF-8 string. `out_transport_mode` may be null or writable.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_connect(
    host_ip: *const c_char,
    tcp_port: u16,
    client_name: *const c_char,
    pin_or_null: *const c_char,
    force_tcp_fallback: u8,
    out_transport_mode: *mut u32,
) -> *mut QsSenderHandle {
    let params = QsSenderConnectParams {
        host_ip,
        tcp_port,
        client_name,
        pin_or_null,
        force_tcp_fallback,
        ..QsSenderConnectParams::default()
    };
    let mut res = QsConnectResult::default();
    let handle = qs_sender_connect_ex(&params, &mut res);
    if !handle.is_null() && !out_transport_mode.is_null() {
        *out_transport_mode = res.transport_mode;
    }
    handle
}

/// Polls the next sender JSON control event (`preempted`, `terminated_by_host`, `force_idr`,
/// `bitrate_hint`, `connection_lost`). Returns `1` if an event was written, `0` on timeout, `< 0` on error/closed.
///
/// # Safety
/// `handle` must be a sender handle from `qs_sender_connect*` or `qs_sender_resume*` (concurrent
/// `qs_sender_disconnect` / `qs_sender_drop_abruptly` is memory-safe). `out_json_buf` must be
/// writable for `buf_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_poll_event(
    handle: *mut QsSenderHandle,
    timeout_ms: u32,
    out_json_buf: *mut c_char,
    buf_len: usize,
) -> i32 {
    if out_json_buf.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let mut shutdown_rx = entry.shutdown_tx.subscribe();
    let res = shared_runtime().block_on(async {
        let mut rx = entry.event_rx.lock().await;
        if let Ok(json_str) = rx.try_recv() {
            return Ok(Some(json_str));
        }
        if *shutdown_rx.borrow() {
            return Err(QS_ERR_CLOSED);
        }
        tokio::select! {
            _ = async {
                while shutdown_rx.changed().await.is_ok() {
                    if *shutdown_rx.borrow() {
                        break;
                    }
                }
            } => Err(QS_ERR_CLOSED),
            res = tokio::time::timeout(Duration::from_millis(u64::from(timeout_ms)), rx.recv()) => {
                match res {
                    Ok(Some(json_str)) => Ok(Some(json_str)),
                    Ok(None) => Err(QS_ERR_CLOSED),
                    Err(_) => Ok(None),
                }
            }
        }
    });

    match res {
        Ok(Some(json_str)) => {
            let rc = write_cstr_out(&json_str, out_json_buf, buf_len);
            if rc == QS_OK {
                1
            } else {
                rc
            }
        }
        Ok(None) => 0,
        Err(rc) => rc,
    }
}

/// Packetizes and sends an encoded video frame over the active sender session.
///
/// # Safety
/// `handle` must be a sender handle (concurrent disconnect is memory-safe and returns `QS_ERR_CLOSED`).
/// `data` must be readable for `data_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    data: *const u8,
    data_len: usize,
) -> i32 {
    qs_sender_send_video_with_encoder(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        0,
        data,
        data_len,
    )
}

/// Like qs_sender_send_video, with sender encoder telemetry (1 hardware, 2 software).
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_with_encoder(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    data: *const u8,
    data_len: usize,
) -> i32 {
    qs_sender_send_video_timed(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        Default::default(),
        data,
        data_len,
    )
}

// Keep the original by-value ABI for clients built before stage diagnostics.
#[derive(Default)]
#[repr(C)]
pub struct LegacyFrameTiming {
    width: u32,
    height: u32,
    fps: u32,
    codec: u32,
    prepare_us: u64,
    encode_us: u64,
    queue_us: u64,
    queue_drops: u64,
    cached: u32,
}

/// Send a frame with local preparation and encoder timings. Timing stays on the sender.
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_timed(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: LegacyFrameTiming,
    data: *const u8,
    data_len: usize,
) -> i32 {
    let timing = crate::performance::FrameTiming {
        width: timing.width,
        height: timing.height,
        fps: timing.fps,
        codec: timing.codec,
        prepare_us: timing.prepare_us,
        encode_us: timing.encode_us,
        queue_us: timing.queue_us,
        queue_drops: timing.queue_drops,
        cached: timing.cached,
        ..Default::default()
    };
    send_profile(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        timing,
        data,
        data_len,
    )
}

#[repr(C)]
pub struct LegacyFrameProfile {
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
}

/// Send a frame with local preparation and encoder timings. Timing stays on the sender.
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_profiled(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: LegacyFrameProfile,
    data: *const u8,
    data_len: usize,
) -> i32 {
    let timing = timing.into();
    send_profile(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        timing,
        data,
        data_len,
    )
}

impl From<LegacyFrameProfile> for crate::performance::FrameTiming {
    fn from(timing: LegacyFrameProfile) -> Self {
        crate::performance::FrameTiming {
            width: timing.width,
            height: timing.height,
            fps: timing.fps,
            codec: timing.codec,
            prepare_us: timing.prepare_us,
            encode_us: timing.encode_us,
            queue_us: timing.queue_us,
            queue_drops: timing.queue_drops,
            cached: timing.cached,
            capture_us: timing.capture_us,
            readback_us: timing.readback_us,
            scale_us: timing.scale_us,
            convert_us: timing.convert_us,
            pipeline_wait_us: timing.pipeline_wait_us,
            target_kbps: timing.target_kbps,
            burst_bytes: timing.burst_bytes,
            pipeline_skips: timing.pipeline_skips,
            ..Default::default()
        }
    }
}

#[repr(C)]
pub struct LegacyFrameProfileV2 {
    base: LegacyFrameProfile,
    gop_frames: u32,
    min_qp: u32,
    controls_requested: u32,
    controls_accepted: u32,
    controls_verified: u32,
}

/// Send a frame with local preparation and encoder timings. Timing stays on the sender.
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_profiled_v2(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: LegacyFrameProfileV2,
    data: *const u8,
    data_len: usize,
) -> i32 {
    qs_sender_send_video_profiled_v3(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        timing,
        0,
        data,
        data_len,
    )
}

/// Send a frame with local preparation and encoder timings. Timing stays on the sender.
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_profiled_v3(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: LegacyFrameProfileV2,
    refresh_request: u32,
    data: *const u8,
    data_len: usize,
) -> i32 {
    qs_sender_send_video_profiled_v4(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        timing,
        refresh_request,
        0,
        0,
        0,
        data,
        data_len,
    )
}

/// Send a frame with local preparation and encoder timings. Timing stays on the sender.
///
/// # Safety
/// Same handle and buffer requirements as qs_sender_send_video.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_video_profiled_v4(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: LegacyFrameProfileV2,
    refresh_request: u32,
    fixed_fps: u32,
    scheduler_late_us: u64,
    replaced_inputs: u64,
    data: *const u8,
    data_len: usize,
) -> i32 {
    let p = timing.base;
    let timing = crate::performance::FrameTiming {
        gop_frames: timing.gop_frames,
        min_qp: timing.min_qp,
        controls_requested: timing.controls_requested,
        controls_accepted: timing.controls_accepted,
        controls_verified: timing.controls_verified,
        refresh_request,
        fixed_fps,
        scheduler_late_us,
        replaced_inputs,
        ..p.into()
    };
    send_profile(
        handle,
        frame_id,
        pts_ms,
        is_keyframe,
        is_codec_config,
        encoder,
        timing,
        data,
        data_len,
    )
}

#[allow(clippy::too_many_arguments)]
unsafe fn send_profile(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    is_keyframe: u8,
    is_codec_config: u8,
    encoder: u8,
    timing: crate::performance::FrameTiming,
    data: *const u8,
    data_len: usize,
) -> i32 {
    use crate::media::EncoderKind;
    let kind = match encoder {
        1 => EncoderKind::Hardware,
        2 => EncoderKind::Software,
        _ => EncoderKind::Unknown,
    };
    if data.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let slice = std::slice::from_raw_parts(data, data_len);
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        match client
            .send_timed_video(
                frame_id,
                pts_ms,
                is_keyframe != 0,
                is_codec_config != 0,
                kind,
                timing,
                slice,
            )
            .await
        {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(SessionError::Media(_)) => QS_ERR_INVALID_INPUT,
            Err(_) => QS_ERR_IO,
        }
    })
}

/// Packetizes and sends an encoded audio frame over the active sender session.
///
/// # Safety
/// `handle` must be a sender handle (concurrent disconnect is memory-safe). `data` must be
/// readable for `data_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_send_audio(
    handle: *mut QsSenderHandle,
    frame_id: u32,
    pts_ms: u32,
    data: *const u8,
    data_len: usize,
) -> i32 {
    if data.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let slice = std::slice::from_raw_parts(data, data_len);
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        match client.send_audio_frame(frame_id, pts_ms, slice).await {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(SessionError::Media(_)) => QS_ERR_INVALID_INPUT,
            Err(_) => QS_ERR_IO,
        }
    })
}

/// Sends a `SWITCH_MODE` control message over the active sender session.
///
/// # Safety
/// `handle` must be a sender handle. `mode` must be a valid NUL-terminated UTF-8 string
/// (`"mirror"`, `"extend"`, `"app_window"`, or `"window"`).
#[no_mangle]
pub unsafe extern "C" fn qs_sender_switch_mode(
    handle: *mut QsSenderHandle,
    mode: *const c_char,
    width: u32,
    height: u32,
    fps: u32,
) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let mode_s = match cstr_to_str(mode) {
        Ok(s) => s,
        Err(rc) => return rc,
    };
    let Some(cast_mode) = parse_cast_mode(mode_s) else {
        return QS_ERR_INVALID_INPUT;
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        match client.switch_mode(cast_mode, width, height, fps).await {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(_) => QS_ERR_IO,
        }
    })
}

/// Sends a `SET_AUDIO` control message over the active sender session.
///
/// # Safety
/// `handle` must be a sender handle (concurrent disconnect is memory-safe).
#[no_mangle]
pub unsafe extern "C" fn qs_sender_set_audio(handle: *mut QsSenderHandle, enabled: u8) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        match client.set_audio(enabled != 0).await {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(_) => QS_ERR_IO,
        }
    })
}

/// Reports the active video encoder settings to a compatible receiver.
///
/// # Safety
/// Pass a sender handle and valid NUL-terminated strings for both fields.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_set_video_profile(
    handle: *mut QsSenderHandle,
    quality: *const c_char,
    bitrate_mode: *const c_char,
    target_kbps: u32,
    fps: u32,
) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    let quality = match cstr_to_str(quality) {
        Ok(value) => value,
        Err(rc) => return rc,
    };
    let mode = match cstr_to_str(bitrate_mode) {
        Ok(value) => value,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else { return QS_ERR_CLOSED };
        match client.set_video_profile(quality, mode, target_kbps, fps).await {
            Ok(()) => QS_OK,
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(_) => QS_ERR_INVALID_INPUT,
        }
    })
}

/// Selects the Direct encoder profile; legacy routes keep PCM.
/// # Safety
/// The handle must be a sender handle.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_set_audio_quality(handle: *mut QsSenderHandle, sample_rate: u32) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else { return QS_ERR_CLOSED };
        if client.set_audio_quality(sample_rate).await { QS_OK } else { QS_ERR_INVALID_INPUT }
    })
}

/// Measures control-channel round-trip time in microseconds via `PING`/`PONG`.
///
/// # Safety
/// `handle` must be a sender handle, and `out_rtt_us` must point to writable `u64` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_ping(handle: *mut QsSenderHandle, out_rtt_us: *mut u64) -> i32 {
    if out_rtt_us.is_null() {
        return QS_ERR_NULL_ARG;
    }
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        match client.ping().await {
            Ok(rtt) => {
                *out_rtt_us = rtt;
                QS_OK
            }
            Err(SessionError::Closed) => QS_ERR_CLOSED,
            Err(_) => QS_ERR_TIMEOUT,
        }
    })
}

/// Copies the active session ID and resume token into caller-provided C string buffers.
///
/// # Safety
/// `handle` must be a sender handle. `out_session_id` and `out_session_token` must point to
/// writable buffers of `session_id_len` and `session_token_len` bytes respectively.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_get_session_credentials(
    handle: *mut QsSenderHandle,
    out_session_id: *mut c_char,
    session_id_len: usize,
    out_session_token: *mut c_char,
    session_token_len: usize,
) -> i32 {
    let entry = match lookup_sender(handle) {
        Ok(e) => e,
        Err(rc) => return rc,
    };
    shared_runtime().block_on(async {
        let guard = entry.client.read().await;
        let Some(client) = guard.as_ref() else {
            return QS_ERR_CLOSED;
        };
        let rc1 = write_cstr_out(&client.welcome().session_id, out_session_id, session_id_len);
        if rc1 != QS_OK {
            return rc1;
        }
        write_cstr_out(
            &client.welcome().session_token,
            out_session_token,
            session_token_len,
        )
    })
}

/// Resumes a dropped QuickScreen Direct TLS 1.3 session within the receiver's reconnect grace
/// window with optional TOFU certificate pinning and structured `QsConnectResult` output.
///
/// # Safety
/// `host_ip`, `session_id`, and `session_token` must be valid NUL-terminated UTF-8 strings.
/// `expected_cert_sha256_or_null` may be null or a valid NUL-terminated UTF-8 string. `out_result`
/// may be null or point to writable `QsConnectResult` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_resume_ex(
    host_ip: *const c_char,
    tcp_port: u16,
    session_id: *const c_char,
    session_token: *const c_char,
    force_tcp_fallback: u8,
    expected_cert_sha256_or_null: *const c_char,
    connect_timeout_ms: u32,
    out_result: *mut QsConnectResult,
) -> *mut QsSenderHandle {
    let mut result = QsConnectResult::default();
    let host_s = match cstr_to_str(host_ip) {
        Ok(s) => s,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let ip: IpAddr = match host_s.parse() {
        Ok(ip) => ip,
        Err(_) => {
            result.status = QS_ERR_INVALID_INPUT;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let sid = match cstr_to_str(session_id) {
        Ok(s) => s.to_string(),
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let tok = match cstr_to_str(session_token) {
        Ok(s) => s.to_string(),
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };
    let expected_cert = match optional_cstr(expected_cert_sha256_or_null) {
        Ok(v) => v,
        Err(rc) => {
            result.status = rc;
            if !out_result.is_null() {
                *out_result = result;
            }
            return ptr::null_mut();
        }
    };

    let connect_timeout = if connect_timeout_ms == 0 {
        Duration::from_secs(5)
    } else {
        Duration::from_millis(u64::from(connect_timeout_ms))
    };

    match shared_runtime().block_on(SenderClient::resume_with_options(
        SocketAddr::new(ip, tcp_port),
        sid,
        tok,
        force_tcp_fallback != 0,
        Duration::from_millis(500),
        expected_cert,
        connect_timeout,
    )) {
        Ok(client) => {
            fill_connect_success(&client, &mut result);
            if !out_result.is_null() {
                *out_result = result;
            }
            register_sender(client)
        }
        Err(err) => {
            fill_connect_error(err, &mut result);
            if !out_result.is_null() {
                *out_result = result;
            }
            ptr::null_mut()
        }
    }
}

/// Legacy resume wrapper without TOFU fingerprint pinning.
///
/// # Safety
/// `host_ip`, `session_id`, and `session_token` must be valid NUL-terminated UTF-8 strings.
/// `out_transport_mode` may be null or point to writable `u32` memory.
#[no_mangle]
pub unsafe extern "C" fn qs_sender_resume(
    host_ip: *const c_char,
    tcp_port: u16,
    session_id: *const c_char,
    session_token: *const c_char,
    force_tcp_fallback: u8,
    out_transport_mode: *mut u32,
) -> *mut QsSenderHandle {
    let mut res = QsConnectResult::default();
    let handle = qs_sender_resume_ex(
        host_ip,
        tcp_port,
        session_id,
        session_token,
        force_tcp_fallback,
        ptr::null(),
        5000,
        &mut res,
    );
    if !handle.is_null() && !out_transport_mode.is_null() {
        *out_transport_mode = res.transport_mode;
    }
    handle
}

/// Abruptly terminates a sender handle without sending `BYE` (simulates network drop for grace-period tests).
///
/// # Safety
/// `handle` may be null, an active handle, or an already-closed handle (double-close is a safe no-op).
#[no_mangle]
pub unsafe extern "C" fn qs_sender_drop_abruptly(handle: *mut QsSenderHandle) {
    if handle.is_null() {
        return;
    }
    let key = handle as usize;
    let entry = sender_registry()
        .write()
        .ok()
        .and_then(|mut reg| reg.remove(&key));
    let Some(entry) = entry else {
        return;
    };

    let _ = entry.shutdown_tx.send(true);
    if let Ok(mut task) = entry.event_pump_task.lock() {
        if let Some(t) = task.take() {
            t.abort();
        }
    }
    shared_runtime().block_on(async {
        let client = {
            let mut guard = entry.client.write().await;
            guard.take()
        };
        if let Some(client) = client {
            client.drop_abruptly();
        }
    });
}

/// Sends `BYE` and closes/unregisters a sender handle, waking any concurrent pollers cleanly without UAF.
///
/// # Safety
/// `handle` may be null, an active handle, or an already-closed handle (double-close is a safe no-op).
#[no_mangle]
pub unsafe extern "C" fn qs_sender_disconnect(handle: *mut QsSenderHandle) {
    if handle.is_null() {
        return;
    }
    let key = handle as usize;
    let entry = sender_registry()
        .write()
        .ok()
        .and_then(|mut reg| reg.remove(&key));
    let Some(entry) = entry else {
        return;
    };

    let _ = entry.shutdown_tx.send(true);
    if let Ok(mut task) = entry.event_pump_task.lock() {
        if let Some(t) = task.take() {
            t.abort();
        }
    }
    shared_runtime().block_on(async {
        let client = {
            let mut guard = entry.client.write().await;
            guard.take()
        };
        if let Some(client) = client {
            let _ = client.bye("user_disconnect").await;
        }
    });
}

fn diagnostic_gate(handle: *mut QsReceiverHandle) -> Option<Arc<crate::quality::Gate>> {
    let entry = lookup_receiver(handle).ok()?;
    shared_runtime().block_on(async {
        entry
            .server
            .read()
            .await
            .as_ref()
            .map(|s| s.diagnostics.clone())
    })
}

/// # Safety
/// device_id must be a NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_set_diagnostic_id(
    handle: *mut QsReceiverHandle,
    device_id: *const c_char,
) -> i32 {
    let (Some(g), Ok(id)) = (diagnostic_gate(handle), cstr_to_str(device_id)) else {
        return -1;
    };
    if id.is_empty() || id.len() > 128 {
        return -1;
    }
    g.set_identity(id);
    0
}

/// Advertise offscreen decode only when a media consumer has been installed.
#[no_mangle]
pub extern "C" fn qs_receiver_attach_diagnostic_decoder(handle: *mut QsReceiverHandle) -> i32 {
    let Some(g) = diagnostic_gate(handle) else {
        return -1;
    };
    g.attach_decoder();
    0
}

#[no_mangle]
pub extern "C" fn qs_receiver_enable_diagnostics(
    handle: *mut QsReceiverHandle,
    enabled: i32,
) -> i32 {
    let Some(g) = diagnostic_gate(handle) else {
        return -1;
    };
    g.enable(enabled == 1);
    0
}

/// # Safety
/// run_id and out must be writable for one u64 and capacity bytes respectively.
#[no_mangle]
pub unsafe extern "C" fn qs_receiver_poll_diagnostic_frame(
    handle: *mut QsReceiverHandle,
    run_id: *mut u64,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    let Some(g) = diagnostic_gate(handle) else {
        return -1;
    };
    if run_id.is_null() || out.is_null() || capacity > isize::MAX as usize {
        return -1;
    }
    g.poll(&mut *run_id, std::slice::from_raw_parts_mut(out, capacity))
}

#[no_mangle]
pub extern "C" fn qs_receiver_report_diagnostic_decode(
    handle: *mut QsReceiverHandle,
    id: u64,
    frames: u32,
    total_us: u64,
    hardware: i32,
) -> i32 {
    let Some(g) = diagnostic_gate(handle) else {
        return -1;
    };
    g.report(id, frames, total_us, hardware)
}

/// # Safety
/// Pass a NUL-terminated request, length readable bytes (or NULL if empty) and capacity writable bytes.
#[no_mangle]
pub unsafe extern "C" fn qs_quality_run(
    request: *const c_char,
    frames: *const u8,
    length: usize,
    elapsed_us: u64,
    out: *mut c_char,
    capacity: usize,
) -> i32 {
    let Ok(request) = cstr_to_str(request) else {
        return QS_ERR_INVALID_INPUT;
    };
    if length > 8 * 1024 * 1024 || (length != 0 && frames.is_null()) {
        return QS_ERR_INVALID_INPUT;
    }
    let bytes = if length == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(frames, length)
    };
    write_cstr_out(
        &crate::quality::run_json(request, bytes, elapsed_us),
        out,
        capacity,
    )
}
