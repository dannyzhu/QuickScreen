mod audio_channel;
mod display;
pub use display::{DisplayState, DisplayTarget};
use audio_channel::AudioChannel;
pub use audio_channel::AudioStats;

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rand::Rng;
use serde::{Deserialize, Serialize};
use subtle::ConstantTimeEq;
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::{broadcast, mpsc, oneshot, watch, Mutex, RwLock};
use tokio::time::timeout;
use tokio_rustls::server::TlsStream as ServerTlsStream;
use tokio_rustls::TlsAcceptor;

use crate::auth::{compute_pin_hmac, generate_nonce, verify_pin_hmac};
use crate::diagnostics::{DecoderSample, ReceiverReport, Transmission, TxCounters};
use crate::discovery::PreemptionPolicy;
use crate::media::{
    make_authenticated_probe_packet, make_nack_packet, parse_nack_packet,
    verify_authenticated_probe_packet, AssembledFrame, EncoderKind, FrameAssembler, MediaHeader,
    MediaPacketizer, PacketType, MEDIA_HEADER_LEN,
};
use crate::tls::{
    build_tls_acceptor, build_tls_connector, tls_server_name, DeviceTlsIdentity, TlsError,
};

pub const TCP_FRAME_MAGIC: u8 = 0x24;
pub const TCP_CHANNEL_CONTROL: u8 = 0x00;
pub const TCP_CHANNEL_MEDIA: u8 = 0x01;
pub const MAX_TCP_FRAME_LEN: usize = 4 * 1024 * 1024;
const DEFAULT_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CastMode {
    Mirror,
    Extend,
    #[serde(alias = "window")]
    AppWindow,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransportMode {
    Udp,
    TcpFallback,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ControlMessage {
    DiagnosticOpen {
        full: bool,
    },
    Hello {
        protocol_version: u8,
        client_id: String,
        client_name: String,
        platform: String,
        supported_codecs: Vec<String>,
        desired_mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
        audio_enabled: bool,
    },
    Challenge {
        nonce: String,
        pin_required: bool,
    },
    Auth {
        pin_hmac: String,
    },
    AudioOpen {
        ticket: String,
        #[serde(default)]
        opus_10ms: bool,
    },
    AudioReady {
        #[serde(default)]
        opus_10ms: bool,
        #[serde(default)]
        udp_port: Option<u16>,
    },
    Welcome {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        audio_ticket: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display: Option<DisplayState>,
        #[serde(default)]
        video_profile: bool,
        session_id: String,
        session_token: String,
        selected_codec: String,
        udp_media_port: u16,
        initial_bitrate_kbps: u32,
        grace_period_sec: u32,
    },
    Reject {
        code: String,
        reason: String,
        current_caster: Option<String>,
    },
    StartStream {
        transport: TransportMode,
    },
    SwitchMode {
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
    },
    DisplayState(DisplayState),
    SelectDisplay { id: String },
    VideoProfile(VideoProfile),
    SetAudio {
        enabled: bool,
    },
    DiagnosticsProbe {
        id: u64,
    },
    DiagnosticsReport {
        id: u64,
        report: Box<ReceiverReport>,
    },
    Ping {
        ts_us: u64,
    },
    Pong {
        ts_us: u64,
    },
    Preempted {
        by_client_name: String,
    },
    Nack {
        seq_nums: Vec<u16>,
    },
    ForceIdr {},
    BitrateHint {
        target_kbps: u32,
    },
    ResumeSession {
        session_id: String,
        session_token: String,
    },
    ResumeOk {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        audio_ticket: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        display: Option<DisplayState>,
        #[serde(default)]
        video_profile: bool,
        udp_media_port: u16,
    },
    Bye {
        reason: String,
    },
}

/// Optional diagnostics. No arbitrary sender text may reach the HUD.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VideoProfile {
    quality: String,
    bitrate_mode: String,
    target_kbps: u32,
    fps: u32,
}

impl VideoProfile {
    fn valid(&self) -> bool {
        matches!(
            self.quality.as_str(),
            "smooth" | "hd" | "original" | "unknown"
        ) && matches!(
            self.bitrate_mode.as_str(),
            "abr" | "cbr" | "vbr" | "unknown"
        ) && self.target_kbps <= 1_000_000
            && self.fps <= 1_000
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WelcomeInfo {
    pub video_profile: bool,
    pub session_id: String,
    pub session_token: String,
    pub selected_codec: String,
    pub udp_media_port: u16,
    pub initial_bitrate_kbps: u32,
    pub grace_period_sec: u32,
}

#[derive(Debug, Error)]
pub enum SessionError {
    #[error("IO error: {0}")]
    Io(#[from] std::io::Error),
    #[error("TLS error: {0}")]
    Tls(#[from] TlsError),
    #[error("server TLS certificate fingerprint mismatch (observed {server_cert_sha256})")]
    TlsUntrusted { server_cert_sha256: String },
    #[error("JSON serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid TCP frame magic byte: 0x{0:02x}")]
    InvalidFrameMagic(u8),
    #[error("TCP frame length {0} exceeds maximum allowed")]
    FrameTooLarge(usize),
    #[error("unexpected TCP channel {0} during control read")]
    UnexpectedChannel(u8),
    #[error("unexpected control message: {0}")]
    UnexpectedMessage(String),
    #[error("PIN required by receiver (nonce={challenge_nonce})")]
    PinRequired {
        challenge_nonce: String,
        server_cert_sha256: String,
    },
    #[error("invalid PIN format")]
    InvalidPinFormat,
    #[error("session rejected by receiver ({code}): {reason}")]
    Rejected {
        code: String,
        reason: String,
        current_caster: Option<String>,
        server_cert_sha256: String,
    },
    #[error("media error: {0}")]
    Media(#[from] crate::media::MediaError),
    #[error("connection closed")]
    Closed,
    #[error("operation timed out")]
    Timeout,
}

pub async fn write_tcp_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    channel: u8,
    payload: &[u8],
) -> Result<(), SessionError> {
    if payload.len() > MAX_TCP_FRAME_LEN {
        return Err(SessionError::FrameTooLarge(payload.len()));
    }
    let mut header = [0u8; 6];
    header[0] = TCP_FRAME_MAGIC;
    header[1] = channel;
    header[2..6].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    writer.write_all(&header).await?;
    writer.write_all(payload).await?;
    writer.flush().await?;
    Ok(())
}

pub async fn read_tcp_frame<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<(u8, Vec<u8>), SessionError> {
    let mut header = [0u8; 6];
    reader.read_exact(&mut header).await?;
    if header[0] != TCP_FRAME_MAGIC {
        return Err(SessionError::InvalidFrameMagic(header[0]));
    }
    let channel = header[1];
    let len = u32::from_be_bytes([header[2], header[3], header[4], header[5]]) as usize;
    if len > MAX_TCP_FRAME_LEN {
        return Err(SessionError::FrameTooLarge(len));
    }
    let mut payload = vec![0u8; len];
    reader.read_exact(&mut payload).await?;
    Ok((channel, payload))
}

pub(crate) async fn write_control_msg<W: AsyncWrite + Unpin>(
    writer: &mut W,
    msg: &ControlMessage,
) -> Result<(), SessionError> {
    #[cfg(test)]
    if matches!(msg, ControlMessage::Welcome { .. })
        && std::env::var_os("QS_REVIEW_FAIL_WELCOME").is_some()
    {
        return Err(SessionError::Closed);
    }
    let bytes = serde_json::to_vec(msg)?;
    write_tcp_frame(writer, TCP_CHANNEL_CONTROL, &bytes).await
}

pub(crate) async fn read_control_msg<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<ControlMessage, SessionError> {
    let (channel, payload) = read_tcp_frame(reader).await?;
    if channel != TCP_CHANNEL_CONTROL {
        return Err(SessionError::UnexpectedChannel(channel));
    }
    Ok(serde_json::from_slice(&payload)?)
}

fn random_hex(num_bytes: usize) -> String {
    let mut buf = vec![0u8; num_bytes];
    rand::thread_rng().fill(&mut buf[..]);
    hex::encode(buf)
}

fn now_us() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_micros() as u64
}

#[derive(Debug, Clone)]
pub struct ReceiverConfig {
    pub tcp_bind: SocketAddr,
    pub udp_bind: SocketAddr,
    pub pin: Option<String>,
    pub preemption_policy: PreemptionPolicy,
    pub supported_codecs: Vec<String>,
    pub grace_period: Duration,
    pub max_bitrate_kbps: u32,
    pub disable_udp_probe_reply: bool,
    pub tls_identity: Option<DeviceTlsIdentity>,
}

impl Default for ReceiverConfig {
    fn default() -> Self {
        Self {
            tcp_bind: SocketAddr::new(
                IpAddr::V4(Ipv4Addr::UNSPECIFIED),
                crate::DEFAULT_CONTROL_PORT,
            ),
            udp_bind: SocketAddr::new(
                IpAddr::V4(Ipv4Addr::UNSPECIFIED),
                crate::DEFAULT_MEDIA_UDP_PORT,
            ),
            pin: None,
            preemption_policy: PreemptionPolicy::LastWins,
            supported_codecs: vec!["h265".into(), "h264".into()],
            grace_period: Duration::from_secs(15),
            max_bitrate_kbps: 40_000,
            disable_udp_probe_reply: false,
            tls_identity: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReceiverEvent {
    SessionConnected {
        session_id: String,
        client_name: String,
        selected_codec: String,
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
        audio_enabled: bool,
    },
    TransportSelected {
        session_id: String,
        transport: TransportMode,
    },
    VideoFrame(AssembledFrame),
    AudioFrame(AssembledFrame),
    SelectDisplay {
        session_id: String,
        id: String,
    },
    ModeSwitched {
        session_id: String,
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
    },
    AudioToggled {
        session_id: String,
        enabled: bool,
    },
    ClientPreempted {
        displaced_client_name: String,
        new_client_name: String,
    },
    ReconnectGraceStarted {
        session_id: String,
        grace_period_sec: u32,
    },
    SessionResumed {
        session_id: String,
    },
    SessionEnded {
        session_id: String,
        reason: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReceiverSessionStats {
    #[serde(flatten)]
    pub audio: AudioStats,
    #[serde(default)]
    pub video_sender: Option<SocketAddr>,
    #[serde(default)]
    pub video_receiver: Option<SocketAddr>,
    #[serde(default)]
    pub video_limit_kbps: u32,
    #[serde(default)]
    pub video_quality: Option<String>,
    #[serde(default)]
    pub video_bitrate_mode: Option<String>,
    #[serde(default)]
    pub video_target_kbps: Option<u32>,
    #[serde(default)]
    pub video_fps: Option<u32>,
    pub session_id: String,
    pub client_id: String,
    pub client_name: String,
    pub client_ip: String,
    pub client_platform: String,
    pub transport: String,
    pub selected_codec: String,
    pub mode: String,
    pub width: u32,
    pub height: u32,
    pub target_fps: u32,
    pub audio_enabled: bool,
    pub rtt_ms: Option<f64>,
    pub rtt_jitter_ms: Option<f64>,
    #[serde(default)]
    pub encoder: EncoderKind,
    pub rx_video_bytes: u64,
    pub rx_audio_bytes: u64,
    pub rx_video_frames: u64,
    pub rx_audio_frames: u64,
    pub rx_packets: u64,
    pub nack_sent_packets: u64,
    pub force_idr_count: u64,
}

#[derive(Debug, Clone)]
struct LivePolicy {
    pin: Option<String>,
    preemption_policy: PreemptionPolicy,
    supported_codecs: Vec<String>,
}

fn normalize_supported_codecs<I, S>(codecs: I) -> Vec<String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut normalized = Vec::new();
    for codec in codecs {
        let token = codec.as_ref().trim().to_ascii_lowercase();
        if !token.is_empty() && !normalized.contains(&token) {
            normalized.push(token);
        }
    }
    normalized
}

enum SessionPhase {
    Active { conn_id: u64 },
    ReconnectGrace { grace_gen: u64 },
}

struct ActiveSession {
    video_profile: Option<VideoProfile>,
    tcp_peer: SocketAddr,
    tcp_local: SocketAddr,
    udp_local: SocketAddr,
    initial_bitrate_kbps: u32,
    audio: AudioStats,
    audio_ticket: String,
    audio_cancel: Option<oneshot::Sender<()>>,
    session_id: String,
    session_token: String,
    client_id: String,
    client_name: String,
    client_ip: String,
    client_platform: String,
    transport: TransportMode,
    selected_codec: String,
    mode: CastMode,
    width: u32,
    height: u32,
    target_fps: u32,
    audio_enabled: bool,
    rtt_ms: Option<f64>,
    rtt_jitter_ms: Option<f64>,
    encoder: EncoderKind,
    rx_video_bytes: u64,
    rx_audio_bytes: u64,
    rx_video_frames: u64,
    rx_audio_frames: u64,
    rx_packets: u64,
    nack_sent_packets: u64,
    force_idr_count: u64,
    phase: SessionPhase,
    ctrl_tx: Option<mpsc::Sender<ControlMessage>>,
    display_tx: watch::Sender<Option<DisplayState>>,
    assembler: FrameAssembler,
    diagnostic_start: std::time::Instant,
    decoder_sample: Option<(std::time::Instant, DecoderSample)>,
    udp_peer: Option<SocketAddr>,
}

impl ActiveSession {
    fn record_shared_audio(&mut self, bytes: usize, sender: SocketAddr, receiver: SocketAddr) {
        if self.audio_enabled {
            self.audio.record("shared", false, bytes, sender, receiver);
            self.rx_audio_bytes = self.rx_audio_bytes.saturating_add(bytes as u64);
            self.rx_audio_frames = self.rx_audio_frames.saturating_add(1);
        }
    }

    fn record_video_frame(&mut self, frame: &AssembledFrame) {
        self.rx_video_bytes = self.rx_video_bytes.saturating_add(frame.data.len() as u64);
        self.rx_video_frames = self.rx_video_frames.saturating_add(1);
        if !frame.is_codec_config {
            self.encoder = frame.encoder;
        }
    }

    fn media_endpoints(&self) -> Option<(SocketAddr, SocketAddr)> {
        if !matches!(self.phase, SessionPhase::Active { .. }) {
            return None;
        }
        match self.transport {
            TransportMode::Udp => Some((self.udp_peer?, self.udp_local)),
            TransportMode::TcpFallback => Some((self.tcp_peer, self.tcp_local)),
        }
    }

    fn to_stats(&self) -> ReceiverSessionStats {
        let (video_sender, video_receiver) = self.media_endpoints().unzip();
        ReceiverSessionStats {
            video_sender,
            video_receiver,
            video_limit_kbps: self.initial_bitrate_kbps,
            video_quality: self.video_profile.as_ref().map(|v| v.quality.clone()),
            video_bitrate_mode: self.video_profile.as_ref().map(|v| v.bitrate_mode.clone()),
            video_target_kbps: self
                .video_profile
                .as_ref()
                .map(|v| v.target_kbps)
                .filter(|&n| n > 0),
            video_fps: self
                .video_profile
                .as_ref()
                .map(|v| v.fps)
                .filter(|&n| n > 0),
            audio: self.audio.clone(),
            session_id: self.session_id.clone(),
            client_id: self.client_id.clone(),
            client_name: self.client_name.clone(),
            client_ip: self.client_ip.clone(),
            client_platform: self.client_platform.clone(),
            transport: match self.transport {
                TransportMode::Udp => "udp".to_string(),
                TransportMode::TcpFallback => "tcp_fallback".to_string(),
            },
            selected_codec: self.selected_codec.clone(),
            mode: match self.mode {
                CastMode::Mirror => "mirror".to_string(),
                CastMode::Extend => "extend".to_string(),
                CastMode::AppWindow => "app_window".to_string(),
            },
            width: self.width,
            height: self.height,
            target_fps: self.target_fps,
            audio_enabled: self.audio_enabled,
            rtt_ms: self.rtt_ms,
            rtt_jitter_ms: self.rtt_jitter_ms,
            encoder: self.encoder,
            rx_video_bytes: self.rx_video_bytes,
            rx_audio_bytes: self.rx_audio_bytes,
            rx_video_frames: self.rx_video_frames,
            rx_audio_frames: self.rx_audio_frames,
            rx_packets: self.rx_packets,
            nack_sent_packets: self.nack_sent_packets,
            force_idr_count: self.force_idr_count,
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn query_tcp_rtt_ms(fd: std::os::unix::io::RawFd) -> Option<(f64, f64)> {
    let mut buf = [0u8; 256];
    let mut len = buf.len() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::IPPROTO_TCP,
            libc::TCP_INFO,
            buf.as_mut_ptr() as *mut libc::c_void,
            &mut len,
        )
    };
    if rc == 0 && (len as usize) >= 76 {
        let rtt_us = u32::from_ne_bytes([buf[68], buf[69], buf[70], buf[71]]);
        let rttvar_us = u32::from_ne_bytes([buf[72], buf[73], buf[74], buf[75]]);
        if rtt_us > 0 {
            return Some((rtt_us as f64 / 1000.0, rttvar_us as f64 / 1000.0));
        }
    }
    None
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn query_tcp_rtt_ms(_fd: i32) -> Option<(f64, f64)> {
    None
}

struct ServerState {
    display: Option<DisplayState>,
    diagnostics: Arc<crate::quality::Gate>,
    next_conn_id: u64,
    next_grace_gen: u64,
    active: Option<ActiveSession>,
    external_busy_caster: Option<String>,
}

// A failed handshake must not retain a session or undo a newer owner's admission.
async fn release_failed_handshake(
    state: &Mutex<ServerState>,
    conn_id: u64,
    events: &broadcast::Sender<ReceiverEvent>,
    control: &broadcast::Sender<ReceiverEvent>,
) {
    let mut state = state.lock().await;
    if matches!(state.active.as_ref().map(|a| &a.phase),
        Some(SessionPhase::Active { conn_id: owner }) if *owner == conn_id)
    {
        if let Some(session) = state.active.take() {
            emit_control_event(
                events,
                control,
                ReceiverEvent::SessionEnded {
                    session_id: session.session_id,
                    reason: "handshake_failed".into(),
                },
            );
        }
    }
}

fn emit_control_event(
    event_tx: &broadcast::Sender<ReceiverEvent>,
    control_event_tx: &broadcast::Sender<ReceiverEvent>,
    event: ReceiverEvent,
) {
    let _ = control_event_tx.send(event.clone());
    let _ = event_tx.send(event);
}

pub struct ReceiverServer {
    pub(crate) diagnostics: Arc<crate::quality::Gate>,
    tcp_addr: SocketAddr,
    udp_addr: SocketAddr,
    cert_sha256: String,
    state: Arc<Mutex<ServerState>>,
    policy: Arc<RwLock<LivePolicy>>,
    event_tx: broadcast::Sender<ReceiverEvent>,
    control_event_tx: broadcast::Sender<ReceiverEvent>,
    shutdown_tx: watch::Sender<bool>,
    accept_task: tokio::task::JoinHandle<()>,
    udp_task: tokio::task::JoinHandle<()>,
}

impl ReceiverServer {
    pub async fn start(config: ReceiverConfig) -> Result<Self, SessionError> {
        let identity = match config.tls_identity.clone() {
            Some(id) => id,
            None => DeviceTlsIdentity::generate()?,
        };
        let cert_sha256 = identity.cert_sha256.clone();
        let tls_acceptor = build_tls_acceptor(&identity)?;

        let tcp_listener = TcpListener::bind(config.tcp_bind).await?;
        let tcp_addr = tcp_listener.local_addr()?;

        let udp_socket = Arc::new(UdpSocket::bind(config.udp_bind).await?);
        configure_udp_socket_buffers(&udp_socket);
        let udp_addr = udp_socket.local_addr()?;

        let (event_tx, _) = broadcast::channel(512);
        let (control_event_tx, _) = broadcast::channel(256);
        let (shutdown_tx, shutdown_rx) = watch::channel(false);

        let diagnostics = Arc::new(crate::quality::Gate::default());
        let state = Arc::new(Mutex::new(ServerState {
            diagnostics: diagnostics.clone(),
            display: None,
            next_conn_id: 1,
            next_grace_gen: 1,
            active: None,
            external_busy_caster: None,
        }));
        let initial_codecs = normalize_supported_codecs(&config.supported_codecs);
        let initial_codecs = if initial_codecs.is_empty() {
            vec!["h265".into(), "h264".into()]
        } else {
            initial_codecs
        };
        let policy = Arc::new(RwLock::new(LivePolicy {
            pin: config.pin.clone(),
            preemption_policy: config.preemption_policy,
            supported_codecs: initial_codecs,
        }));
        let config = Arc::new(config);

        let udp_task = {
            let udp_socket = Arc::clone(&udp_socket);
            let state = Arc::clone(&state);
            let event_tx = event_tx.clone();
            let config = Arc::clone(&config);
            let mut shutdown_rx = shutdown_rx.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                loop {
                    tokio::select! {
                        _ = shutdown_rx.changed() => {
                            if *shutdown_rx.borrow() {
                                break;
                            }
                        }
                        recv = udp_socket.recv_from(&mut buf) => {
                            let (len, peer) = match recv {
                                Ok(v) => v,
                                Err(_) => break,
                            };
                            let pkt = &buf[..len];
                            let Ok(hdr) = MediaHeader::from_bytes(pkt) else {
                                continue;
                            };
                            match hdr.pkt_type {
                                PacketType::Probe => {
                                    let authenticated = {
                                        let mut guard = state.lock().await;
                                        if let Some(active) = guard.active.as_mut() {
                                            if matches!(active.phase, SessionPhase::Active { .. })
                                                && verify_authenticated_probe_packet(
                                                    pkt,
                                                    &active.session_id,
                                                    &active.session_token,
                                                )
                                            {
                                                active.udp_peer = Some(peer);
                                                true
                                            } else {
                                                false
                                            }
                                        } else {
                                            false
                                        }
                                    };
                                    if authenticated && !config.disable_udp_probe_reply {
                                        let _ = udp_socket.send_to(pkt, peer).await;
                                    }
                                }
                                PacketType::Video | PacketType::Audio => {
                                    let (out, ctrl_tx) = {
                                        let mut guard = state.lock().await;
                                        let Some(active) = guard.active.as_mut() else {
                                            continue;
                                        };
                                        if !matches!(active.phase, SessionPhase::Active { .. }) {
                                            continue;
                                        }
                                        if active.udp_peer != Some(peer) {
                                            // Discard unauthenticated or stale displaced session packets
                                            continue;
                                        }
                                        active.rx_packets = active.rx_packets.saturating_add(1);
                                        let out = active.assembler.push_packet(pkt);
                                        if let Ok(ref assembled) = out {
                                            if !assembled.nack_seqs.is_empty() {
                                                active.nack_sent_packets = active
                                                    .nack_sent_packets
                                                    .saturating_add(assembled.nack_seqs.len() as u64);
                                            }
                                            if assembled.request_force_idr {
                                                active.force_idr_count =
                                                    active.force_idr_count.saturating_add(1);
                                            }
                                            if let Some(ref frame) = assembled.frame {
                                                match frame.pkt_type {
                                                    PacketType::Video => {
                                                        active.record_video_frame(frame);
                                                    }
                                                    PacketType::Audio => {
                                                        active.record_shared_audio(frame.data.len(), peer, active.udp_local);
                                                    }
                                                    _ => {}
                                                }
                                            }
                                        }
                                        (out, active.ctrl_tx.clone())
                                    };
                                    if let Ok(out) = out {
                                        if !out.nack_seqs.is_empty() {
                                            if let Ok(nack_pkt) = make_nack_packet(&out.nack_seqs) {
                                                let _ = udp_socket.send_to(&nack_pkt, peer).await;
                                            }
                                        }
                                        if out.request_force_idr {
                                            if let Some(tx) = ctrl_tx {
                                                let _ = tx.try_send(ControlMessage::ForceIdr {});
                                            }
                                        }
                                        if let Some(frame) = out.frame {
                                            let ev = match frame.pkt_type {
                                                PacketType::Video => ReceiverEvent::VideoFrame(frame),
                                                PacketType::Audio => ReceiverEvent::AudioFrame(frame),
                                                _ => continue,
                                            };
                                            let _ = event_tx.send(ev);
                                        }
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                }
            })
        };

        let accept_task = {
            let state = Arc::clone(&state);
            let policy = Arc::clone(&policy);
            let event_tx = event_tx.clone();
            let control_event_tx = control_event_tx.clone();
            let config = Arc::clone(&config);
            let mut shutdown_rx = shutdown_rx.clone();
            tokio::spawn(async move {
                loop {
                    tokio::select! {
                        _ = shutdown_rx.changed() => {
                            if *shutdown_rx.borrow() {
                                break;
                            }
                        }
                        accepted = tcp_listener.accept() => {
                            let (stream, peer) = match accepted {
                                Ok(v) => v,
                                Err(_) => break,
                            };
                            let _ = stream.set_nodelay(true);
                            let state = Arc::clone(&state);
                            let policy = Arc::clone(&policy);
                            let event_tx = event_tx.clone();
                            let control_event_tx = control_event_tx.clone();
                            let config = Arc::clone(&config);
                            let tls_acceptor = tls_acceptor.clone();
                            let udp_port = udp_addr.port();
                            let shutdown_rx = shutdown_rx.clone();
                            tokio::spawn(async move {
                                let Ok(Ok(tls_stream)) = timeout(
                                    DEFAULT_CONNECT_TIMEOUT,
                                    accept_tls_stream(tls_acceptor, stream),
                                )
                                .await
                                else {
                                    return;
                                };
                                let _ = handle_tcp_connection(
                                    tls_stream,
                                    peer,
                                    state,
                                    policy,
                                    event_tx,
                                    control_event_tx,
                                    config,
                                    udp_port,
                                    shutdown_rx,
                                )
                                .await;
                            });
                        }
                    }
                }
            })
        };

        Ok(Self {
            diagnostics,
            tcp_addr,
            udp_addr,
            cert_sha256,
            state,
            policy,
            event_tx,
            control_event_tx,
            shutdown_tx,
            accept_task,
            udp_task,
        })
    }

    pub fn tcp_addr(&self) -> SocketAddr {
        self.tcp_addr
    }

    pub fn udp_addr(&self) -> SocketAddr {
        self.udp_addr
    }

    pub fn cert_sha256(&self) -> &str {
        &self.cert_sha256
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<ReceiverEvent> {
        self.event_tx.subscribe()
    }

    pub fn subscribe_control_events(&self) -> broadcast::Receiver<ReceiverEvent> {
        self.control_event_tx.subscribe()
    }

    pub async fn session_stats(&self) -> Option<ReceiverSessionStats> {
        let guard = self.state.lock().await;
        guard.active.as_ref().map(ActiveSession::to_stats)
    }

    pub async fn update_policy(&self, pin: Option<String>, preemption_policy: PreemptionPolicy) {
        let mut guard = self.policy.write().await;
        if guard.pin != pin {
            self.diagnostics.abort();
        }
        guard.pin = pin;
        guard.preemption_policy = preemption_policy;
    }

    pub async fn set_supported_codecs(&self, codecs: Vec<String>) {
        let normalized = normalize_supported_codecs(codecs);
        if normalized.is_empty() {
            return;
        }
        let mut guard = self.policy.write().await;
        guard.supported_codecs = normalized;
    }

    pub async fn set_external_busy(&self, caster_name: Option<String>) {
        let mut guard = self.state.lock().await;
        guard.external_busy_caster = caster_name.filter(|s| !s.is_empty());
        if guard.external_busy_caster.is_some() {
            guard.diagnostics.abort();
        }
    }

    pub async fn preempt_active(&self, by_client_name: &str) -> bool {
        let taken = {
            let mut guard = self.state.lock().await;
            guard.active.take()
        };
        if let Some(active) = taken {
            if let Some(tx) = active.ctrl_tx {
                let _ = tx
                    .send(ControlMessage::Preempted {
                        by_client_name: by_client_name.to_string(),
                    })
                    .await;
            }
            emit_control_event(
                &self.event_tx,
                &self.control_event_tx,
                ReceiverEvent::SessionEnded {
                    session_id: active.session_id,
                    reason: "preempted_by_airplay".to_string(),
                },
            );
            true
        } else {
            false
        }
    }

    pub async fn force_disconnect(&self, reason: &str) -> bool {
        let taken = {
            let mut guard = self.state.lock().await;
            guard.active.take()
        };
        if let Some(active) = taken {
            if let Some(tx) = active.ctrl_tx {
                let _ = tx
                    .send(ControlMessage::Bye {
                        reason: reason.to_string(),
                    })
                    .await;
            }
            emit_control_event(
                &self.event_tx,
                &self.control_event_tx,
                ReceiverEvent::SessionEnded {
                    session_id: active.session_id,
                    reason: reason.to_string(),
                },
            );
            true
        } else {
            false
        }
    }

    pub async fn update_decoder_sample(&self, session_id: &str, sample: DecoderSample) -> bool {
        let mut guard = self.state.lock().await;
        let Some(active) = guard.active.as_mut() else {
            return false;
        };
        if active.session_id != session_id || !matches!(active.phase, SessionPhase::Active { .. }) {
            return false;
        }
        active.decoder_sample = Some((std::time::Instant::now(), sample));
        true
    }

    pub async fn request_keyframe(&self) -> bool {
        let tx = {
            let guard = self.state.lock().await;
            match guard.active.as_ref() {
                Some(active) if matches!(active.phase, SessionPhase::Active { .. }) => {
                    active.ctrl_tx.clone()
                }
                _ => None,
            }
        };
        if let Some(tx) = tx {
            tx.try_send(ControlMessage::ForceIdr {}).is_ok()
        } else {
            false
        }
    }

    pub async fn shutdown(self) {
        self.diagnostics.enable(false);
        let _ = self.shutdown_tx.send(true);
        let _ = self.accept_task.await;
        let _ = self.udp_task.await;
    }
}

async fn accept_tls_stream(
    acceptor: TlsAcceptor,
    stream: TcpStream,
) -> std::io::Result<ServerTlsStream<TcpStream>> {
    acceptor.accept(stream).await
}

#[allow(clippy::too_many_arguments)]
async fn handle_tcp_connection(
    mut stream: ServerTlsStream<TcpStream>,
    peer_addr: SocketAddr,
    state: Arc<Mutex<ServerState>>,
    policy: Arc<RwLock<LivePolicy>>,
    event_tx: broadcast::Sender<ReceiverEvent>,
    control_event_tx: broadcast::Sender<ReceiverEvent>,
    config: Arc<ReceiverConfig>,
    udp_port: u16,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<(), SessionError> {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let tcp_raw_fd = {
        use std::os::unix::io::AsRawFd;
        stream.get_ref().0.as_raw_fd()
    };
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let tcp_raw_fd: i32 = -1;
    let peer_ip_str = peer_addr.ip().to_string();
    let tcp_local = stream.get_ref().0.local_addr()?;
    // Direct sends UDP to the same host as the control connection. A
    // wildcard listener only tells us the bound port, not the selected IP.
    let mut udp_local = config.udp_bind;
    udp_local.set_port(udp_port);
    if udp_local.ip().is_unspecified() {
        udp_local.set_ip(tcp_local.ip());
    }

    let first_msg = timeout(DEFAULT_CONNECT_TIMEOUT, read_control_msg(&mut stream))
        .await
        .map_err(|_| SessionError::Timeout)??;

    // Coalesce hotplug bursts separately from the control queue. Replacing the
    // active connection (including RESUME) also replaces its private subscriber.
    let (display_tx, mut display_rx) = watch::channel(None);
    let (session_id, conn_id, mut ctrl_rx) = match first_msg {
        ControlMessage::AudioOpen { ticket, opus_10ms } => {
            return audio_channel::receive(
                stream,
                ticket,
                opus_10ms,
                peer_ip_str,
                state,
                event_tx,
                shutdown_rx,
            )
            .await;
        }
        ControlMessage::DiagnosticOpen { full } => {
            let pin = policy.read().await.pin.clone();
            let (gate, busy) = {
                let guard = state.lock().await;
                let busy = guard.active.is_some() || guard.external_busy_caster.is_some();
                (guard.diagnostics.clone(), busy)
            };
            let check = || async {
                let policy = policy.read().await;
                let guard = state.lock().await;
                if guard.active.is_some()
                    || guard.external_busy_caster.is_some()
                    || policy.pin != pin
                {
                    return None;
                }
                gate.begin()
            };
            crate::quality::serve(&mut stream, full, &gate, busy, pin.as_deref(), check).await;
            return Ok(());
        }
        ControlMessage::Hello {
            client_id,
            client_name,
            platform,
            supported_codecs,
            desired_mode,
            width,
            height,
            fps,
            audio_enabled,
            ..
        } => {
            let live_policy = policy.read().await.clone();
            if live_policy.preemption_policy == PreemptionPolicy::FirstLocked {
                let external_caster = {
                    let guard = state.lock().await;
                    if guard.active.is_none() {
                        guard.external_busy_caster.clone()
                    } else {
                        None
                    }
                };
                if let Some(caster) = external_caster {
                    let _ = write_control_msg(
                        &mut stream,
                        &ControlMessage::Reject {
                            code: "BUSY_LOCKED".into(),
                            reason: "Receiver is locked by active caster".into(),
                            current_caster: Some(caster),
                        },
                    )
                    .await;
                    return Ok(());
                }
            }

            if let Some(expected_pin) = live_policy.pin.as_deref() {
                let nonce = generate_nonce();
                write_control_msg(
                    &mut stream,
                    &ControlMessage::Challenge {
                        nonce: nonce.clone(),
                        pin_required: true,
                    },
                )
                .await?;

                let auth_msg = timeout(DEFAULT_CONNECT_TIMEOUT, read_control_msg(&mut stream))
                    .await
                    .map_err(|_| SessionError::Timeout)??;
                match auth_msg {
                    ControlMessage::Auth { pin_hmac } => {
                        if !verify_pin_hmac(&nonce, expected_pin, &pin_hmac) {
                            let _ = write_control_msg(
                                &mut stream,
                                &ControlMessage::Reject {
                                    code: "INVALID_PIN".into(),
                                    reason: "Invalid 4-digit PIN".into(),
                                    current_caster: None,
                                },
                            )
                            .await;
                            return Ok(());
                        }
                    }
                    _ => {
                        let _ = write_control_msg(
                            &mut stream,
                            &ControlMessage::Reject {
                                code: "AUTH_REQUIRED".into(),
                                reason: "Expected AUTH response".into(),
                                current_caster: None,
                            },
                        )
                        .await;
                        return Ok(());
                    }
                }
            }

            let server_codecs = policy.read().await.supported_codecs.clone();
            let selected_codec = supported_codecs
                .iter()
                .map(|c| c.trim().to_ascii_lowercase())
                .find(|c| !c.is_empty() && server_codecs.contains(c))
                .unwrap_or_else(|| {
                    server_codecs
                        .first()
                        .cloned()
                        .unwrap_or_else(|| "h264".to_string())
                });

            let audio_ticket = random_hex(16);
            let (ctrl_tx, ctrl_rx) = mpsc::channel::<ControlMessage>(64);
            let session_id = format!("sess-{}", random_hex(6));
            let session_token = format!("tok_{}", random_hex(16));

            let current_policy = policy.read().await.preemption_policy;
            let (conn_id, displaced_tx_and_name, display) = {
                let mut guard = state.lock().await;
                if current_policy == PreemptionPolicy::FirstLocked {
                    let locked_by = guard
                        .active
                        .as_ref()
                        .map(|existing| existing.client_name.clone())
                        .or_else(|| guard.external_busy_caster.clone());
                    if let Some(caster) = locked_by {
                        drop(guard);
                        let _ = write_control_msg(
                            &mut stream,
                            &ControlMessage::Reject {
                                code: "BUSY_LOCKED".into(),
                                reason: "Receiver is locked by active caster".into(),
                                current_caster: Some(caster),
                            },
                        )
                        .await;
                        return Ok(());
                    }
                }

                let displaced = guard
                    .active
                    .take()
                    .map(|old| (old.ctrl_tx, old.client_name));
                let conn_id = guard.next_conn_id;
                guard.next_conn_id += 1;
                let initial_rtt = query_tcp_rtt_ms(tcp_raw_fd);
                guard.diagnostics.abort();
                guard.active = Some(ActiveSession {
                    video_profile: None,
                    tcp_peer: peer_addr,
                    tcp_local,
                    udp_local,
                    initial_bitrate_kbps: config.max_bitrate_kbps,
                    audio: AudioStats::default(),
                    audio_ticket: audio_ticket.clone(),
                    audio_cancel: None,
                    session_id: session_id.clone(),
                    session_token: session_token.clone(),
                    client_id: client_id.clone(),
                    client_name: client_name.clone(),
                    client_ip: peer_ip_str.clone(),
                    client_platform: platform.clone(),
                    transport: TransportMode::Udp,
                    selected_codec: selected_codec.clone(),
                    mode: desired_mode,
                    width,
                    height,
                    target_fps: fps,
                    audio_enabled,
                    rtt_ms: initial_rtt.map(|(r, _)| r),
                    rtt_jitter_ms: initial_rtt.map(|(_, j)| j),
                    encoder: EncoderKind::Unknown,
                    rx_video_bytes: 0,
                    rx_audio_bytes: 0,
                    rx_video_frames: 0,
                    rx_audio_frames: 0,
                    rx_packets: 0,
                    nack_sent_packets: 0,
                    force_idr_count: 0,
                    phase: SessionPhase::Active { conn_id },
                    ctrl_tx: Some(ctrl_tx),
                    display_tx,
                    assembler: FrameAssembler::new(),
                    diagnostic_start: std::time::Instant::now(),
                    decoder_sample: None,
                    udp_peer: None,
                });
                (conn_id, displaced, guard.display.clone())
            };

            if let Some((old_tx, displaced_name)) = displaced_tx_and_name {
                if let Some(tx) = old_tx {
                    let _ = tx
                        .send(ControlMessage::Preempted {
                            by_client_name: client_name.clone(),
                        })
                        .await;
                }
                emit_control_event(
                    &event_tx,
                    &control_event_tx,
                    ReceiverEvent::ClientPreempted {
                        displaced_client_name: displaced_name,
                        new_client_name: client_name.clone(),
                    },
                );
            }

            let grace_period_sec = config.grace_period.as_secs().max(1) as u32;
            if let Err(error) = write_control_msg(
                &mut stream,
                &ControlMessage::Welcome {
                    audio_ticket: Some(audio_ticket),
                    display,
                    video_profile: true,
                    session_id: session_id.clone(),
                    session_token,
                    selected_codec: selected_codec.clone(),
                    udp_media_port: udp_port,
                    initial_bitrate_kbps: config.max_bitrate_kbps,
                    grace_period_sec,
                },
            )
            .await
            {
                release_failed_handshake(&state, conn_id, &event_tx, &control_event_tx).await;
                return Err(error);
            }

            emit_control_event(
                &event_tx,
                &control_event_tx,
                ReceiverEvent::SessionConnected {
                    session_id: session_id.clone(),
                    client_name,
                    selected_codec,
                    mode: desired_mode,
                    width,
                    height,
                    fps,
                    audio_enabled,
                },
            );

            (session_id, conn_id, ctrl_rx)
        }
        ControlMessage::ResumeSession {
            session_id,
            session_token,
        } => {
            let audio_ticket = random_hex(16);
            let (ctrl_tx, ctrl_rx) = mpsc::channel::<ControlMessage>(64);
            let (conn_id, display) = {
                let mut guard = state.lock().await;
                let valid = match guard.active.as_ref() {
                    Some(active) => {
                        active.session_id == session_id
                            && bool::from(
                                active
                                    .session_token
                                    .as_bytes()
                                    .ct_eq(session_token.as_bytes()),
                            )
                    }
                    None => false,
                };

                if !valid {
                    drop(guard);
                    let _ = write_control_msg(
                        &mut stream,
                        &ControlMessage::Reject {
                            code: "INVALID_SESSION".into(),
                            reason: "Session token invalid or expired".into(),
                            current_caster: None,
                        },
                    )
                    .await;
                    return Ok(());
                }

                let conn_id = guard.next_conn_id;
                guard.next_conn_id += 1;
                if let Some(active) = guard.active.as_mut() {
                    active.audio_cancel = None;
                    active.audio.clear_route();
                    active.video_profile = None;
                    active.audio_ticket = audio_ticket.clone();
                    active.client_ip = peer_ip_str.clone();
                    active.tcp_peer = peer_addr;
                    active.tcp_local = tcp_local;
                    active.udp_local = udp_local;
                    active.transport = TransportMode::Udp;
                    if let Some((rtt, jitter)) = query_tcp_rtt_ms(tcp_raw_fd) {
                        active.rtt_ms = Some(rtt);
                        active.rtt_jitter_ms = Some(jitter);
                    }
                    active.phase = SessionPhase::Active { conn_id };
                    active.ctrl_tx = Some(ctrl_tx);
                    active.display_tx = display_tx;
                    active.assembler = FrameAssembler::new();
                    active.diagnostic_start = std::time::Instant::now();
                    active.decoder_sample = None;
                    active.encoder = EncoderKind::Unknown;
                    active.udp_peer = None;
                }
                (conn_id, guard.display.clone())
            };

            if let Err(error) = write_control_msg(
                &mut stream,
                &ControlMessage::ResumeOk {
                    audio_ticket: Some(audio_ticket),
                    display,
                    video_profile: true,
                    udp_media_port: udp_port,
                },
            )
            .await
            {
                release_failed_handshake(&state, conn_id, &event_tx, &control_event_tx).await;
                return Err(error);
            }
            emit_control_event(
                &event_tx,
                &control_event_tx,
                ReceiverEvent::SessionResumed {
                    session_id: session_id.clone(),
                },
            );

            (session_id, conn_id, ctrl_rx)
        }
        other => {
            let _ = write_control_msg(
                &mut stream,
                &ControlMessage::Reject {
                    code: "PROTOCOL_ERROR".into(),
                    reason: format!("Expected HELLO or RESUME_SESSION, got {other:?}"),
                    current_caster: None,
                },
            )
            .await;
            return Ok(());
        }
    };

    let (mut reader, mut writer) = tokio::io::split(stream);
    let (term_done_tx, mut term_done_rx) = oneshot::channel::<String>();

    let writer_task = tokio::spawn(async move {
        let mut term_done_tx = Some(term_done_tx);
        loop {
            let msg = tokio::select! {
                biased;
                msg = ctrl_rx.recv() => match msg {
                    Some(msg) => msg,
                    None => break,
                },
                Ok(()) = display_rx.changed() => {
                    let Some(display) = display_rx.borrow_and_update().clone() else { continue };
                    ControlMessage::DisplayState(display)
                }
            };
            let term_reason = match &msg {
                ControlMessage::Preempted { .. } => Some("preempted".to_string()),
                ControlMessage::Bye { reason } => Some(reason.clone()),
                _ => None,
            };
            if write_control_msg(&mut writer, &msg).await.is_err() {
                break;
            }
            if let Some(reason) = term_reason {
                let _ = writer.shutdown().await;
                if let Some(tx) = term_done_tx.take() {
                    let _ = tx.send(reason);
                }
                break;
            }
        }
    });

    let mut clean_bye_reason: Option<String> = None;

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    clean_bye_reason = Some("server_shutdown".into());
                    break;
                }
            }
            res = &mut term_done_rx => {
                clean_bye_reason = Some(res.unwrap_or_else(|_| "preempted".into()));
                break;
            }
            frame = read_tcp_frame(&mut reader) => {
                let (channel, payload) = match frame {
                    Ok(v) => v,
                    Err(_) => break,
                };
                match channel {
                    TCP_CHANNEL_CONTROL => {
                        let Ok(msg) = serde_json::from_slice::<ControlMessage>(&payload) else {
                            continue;
                        };
                        match msg {
                            ControlMessage::StartStream { transport } => {
                                {
                                    let mut guard = state.lock().await;
                                    if let Some(active) = guard.active.as_mut() {
                                        if matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                            active.transport = transport;
                                        }
                                    }
                                }
                                emit_control_event(
                                    &event_tx,
                                    &control_event_tx,
                                    ReceiverEvent::TransportSelected {
                                        session_id: session_id.clone(),
                                        transport,
                                    },
                                );
                            }
                            ControlMessage::SelectDisplay { id } => {
                                let guard = state.lock().await;
                                if guard.active.as_ref().is_some_and(|active| {
                                    matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id)
                                }) && guard.display.as_ref().is_some_and(|display| display.permits(&id)) {
                                    emit_control_event(&event_tx, &control_event_tx,
                                        ReceiverEvent::SelectDisplay { session_id: session_id.clone(), id });
                                }
                            }
                            ControlMessage::SwitchMode { mode, width, height, fps } => {
                                {
                                    let mut guard = state.lock().await;
                                    if let Some(active) = guard.active.as_mut() {
                                        if matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                            active.mode = mode;
                                            active.decoder_sample = None;
                                            active.encoder = EncoderKind::Unknown;
                                            active.width = width;
                                            active.height = height;
                                            active.target_fps = fps;
                                        }
                                    }
                                }
                                emit_control_event(
                                    &event_tx,
                                    &control_event_tx,
                                    ReceiverEvent::ModeSwitched {
                                        session_id: session_id.clone(),
                                        mode,
                                        width,
                                        height,
                                        fps,
                                    },
                                );
                            }
                            ControlMessage::VideoProfile(profile) if profile.valid() => {
                                let mut guard = state.lock().await;
                                if let Some(active) = guard.active.as_mut() {
                                    if matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                        active.video_profile = Some(profile);
                                    }
                                }
                            }
                            ControlMessage::SetAudio { enabled } => {
                                {
                                    let mut guard = state.lock().await;
                                    if let Some(active) = guard.active.as_mut() {
                                        if matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                            active.audio_enabled = enabled;
                                            if !enabled {
                                                active.audio_cancel = None;
                                                active.audio.clear_route();
                                            }
                                        }
                                    }
                                }
                                emit_control_event(
                                    &event_tx,
                                    &control_event_tx,
                                    ReceiverEvent::AudioToggled {
                                        session_id: session_id.clone(),
                                        enabled,
                                    },
                                );
                            }
                            ControlMessage::DiagnosticsProbe { id } => {
                                // Only a debug TV publishes a decoder sample. Never send
                                // the general session stats (they include client identity).
                                let guard = state.lock().await;
                                if let Some(a) = guard.active.as_ref().filter(|a|
                                    matches!(a.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id)
                                ) {
                                    if let (Some(tx), Some((at, decoder))) = (&a.ctrl_tx, &a.decoder_sample) {
                                        let report = ReceiverReport {
                                            elapsed_us: a.diagnostic_start.elapsed().as_micros() as u64,
                                            media: a.assembler.reception.clone(),
                                            nack_requested: a.nack_sent_packets,
                                            force_idr: a.force_idr_count,
                                            video_bytes: a.rx_video_bytes,
                                            video_frames: a.rx_video_frames,
                                            decoder_age_us: at.elapsed().as_micros() as u64,
                                            decoder: decoder.clone(),
                                        };
                                        let _ = tx.try_send(ControlMessage::DiagnosticsReport { id, report: Box::new(report) });
                                    }
                                }
                            }
                            ControlMessage::Ping { ts_us } => {
                                let sampled_rtt = query_tcp_rtt_ms(tcp_raw_fd);
                                let tx = {
                                    let mut guard = state.lock().await;
                                    guard.active.as_mut().and_then(|a| {
                                        if matches!(a.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                            if let Some((rtt, jitter)) = sampled_rtt {
                                                a.rtt_ms = Some(rtt);
                                                a.rtt_jitter_ms = Some(jitter);
                                            }
                                            a.ctrl_tx.clone()
                                        } else {
                                            None
                                        }
                                    })
                                };
                                if let Some(tx) = tx {
                                    let _ = tx.send(ControlMessage::Pong { ts_us }).await;
                                }
                            }
                            ControlMessage::Bye { reason } => {
                                clean_bye_reason = Some(reason);
                                break;
                            }
                            _ => {}
                        }
                    }
                    TCP_CHANNEL_MEDIA => {
                        let (out, ctrl_tx) = {
                            let mut guard = state.lock().await;
                            let Some(active) = guard.active.as_mut() else {
                                break;
                            };
                            if !matches!(active.phase, SessionPhase::Active { conn_id: cid } if cid == conn_id) {
                                break;
                            }
                            active.rx_packets = active.rx_packets.saturating_add(1);
                            let out = active.assembler.push_packet(&payload);
                            if let Ok(ref assembled) = out {
                                if !assembled.nack_seqs.is_empty() {
                                    active.nack_sent_packets = active
                                        .nack_sent_packets
                                        .saturating_add(assembled.nack_seqs.len() as u64);
                                }
                                if assembled.request_force_idr {
                                    active.force_idr_count =
                                        active.force_idr_count.saturating_add(1);
                                }
                                if let Some(ref frame) = assembled.frame {
                                    match frame.pkt_type {
                                        PacketType::Video => {
                                            active.record_video_frame(frame);
                                        }
                                        PacketType::Audio => {
                                            active.record_shared_audio(frame.data.len(), peer_addr, tcp_local);
                                        }
                                        _ => {}
                                    }
                                }
                            }
                            (out, active.ctrl_tx.clone())
                        };
                        if let Ok(out) = out {
                            if !out.nack_seqs.is_empty() {
                                if let Some(tx) = &ctrl_tx {
                                    let _ = tx.try_send(ControlMessage::Nack { seq_nums: out.nack_seqs });
                                }
                            }
                            if out.request_force_idr {
                                if let Some(tx) = &ctrl_tx {
                                    let _ = tx.try_send(ControlMessage::ForceIdr {});
                                }
                            }
                            if let Some(frame) = out.frame {
                                let ev = match frame.pkt_type {
                                    PacketType::Video => ReceiverEvent::VideoFrame(frame),
                                    PacketType::Audio => ReceiverEvent::AudioFrame(frame),
                                    _ => continue,
                                };
                                let _ = event_tx.send(ev);
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    // Check if this connection is still the active connection
    let mut start_grace: Option<(String, u64)> = None;
    {
        let mut guard = state.lock().await;
        let is_still_owner = matches!(
            guard.active.as_ref().map(|a| &a.phase),
            Some(SessionPhase::Active { conn_id: cid }) if *cid == conn_id
        );
        if is_still_owner {
            if let Some(reason) = clean_bye_reason {
                let ended_sid = guard
                    .active
                    .take()
                    .map(|a| a.session_id)
                    .unwrap_or_else(|| session_id.clone());
                emit_control_event(
                    &event_tx,
                    &control_event_tx,
                    ReceiverEvent::SessionEnded {
                        session_id: ended_sid,
                        reason,
                    },
                );
            } else {
                // Unexpected connection drop -> enter 15s (configurable) reconnect grace period
                let grace_gen = guard.next_grace_gen;
                guard.next_grace_gen += 1;
                if let Some(active) = guard.active.as_mut() {
                    active.audio_cancel = None;
                    active.audio.clear_route();
                    active.video_profile = None;
                    active.phase = SessionPhase::ReconnectGrace { grace_gen };
                    active.ctrl_tx = None;
                    active.udp_peer = None;
                    start_grace = Some((active.session_id.clone(), grace_gen));
                }
            }
        }
    }

    if let Some((grace_session_id, grace_gen)) = start_grace {
        let grace_period = config.grace_period;
        emit_control_event(
            &event_tx,
            &control_event_tx,
            ReceiverEvent::ReconnectGraceStarted {
                session_id: grace_session_id.clone(),
                grace_period_sec: grace_period.as_secs().max(1) as u32,
            },
        );

        let state = Arc::clone(&state);
        let event_tx = event_tx.clone();
        let control_event_tx = control_event_tx.clone();
        tokio::spawn(async move {
            tokio::time::sleep(grace_period).await;
            let mut guard = state.lock().await;
            let expired = matches!(
                guard.active.as_ref().map(|a| &a.phase),
                Some(SessionPhase::ReconnectGrace { grace_gen: g }) if *g == grace_gen
            );
            if expired {
                let ended_sid = guard
                    .active
                    .take()
                    .map(|a| a.session_id)
                    .unwrap_or(grace_session_id);
                emit_control_event(
                    &event_tx,
                    &control_event_tx,
                    ReceiverEvent::SessionEnded {
                        session_id: ended_sid,
                        reason: "reconnect_timeout".into(),
                    },
                );
            }
        });
    }

    writer_task.abort();
    let _ = writer_task.await;
    Ok(())
}

#[derive(Debug, Clone)]
pub struct SenderConfig {
    pub client_id: String,
    pub client_name: String,
    pub platform: String,
    pub supported_codecs: Vec<String>,
    pub desired_mode: CastMode,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub audio_enabled: bool,
    pub pin: Option<String>,
    pub udp_probe_timeout: Duration,
    pub force_tcp_fallback: bool,
    pub expected_server_cert_sha256: Option<String>,
    pub connect_timeout: Duration,
}

impl Default for SenderConfig {
    fn default() -> Self {
        Self {
            client_id: format!("client-{}", random_hex(4)),
            client_name: "QuickScreen Desktop".into(),
            platform: "macos".into(),
            supported_codecs: vec!["h265".into(), "h264".into()],
            desired_mode: CastMode::Extend,
            width: 1920,
            height: 1080,
            fps: 60,
            audio_enabled: true,
            pin: None,
            udp_probe_timeout: Duration::from_millis(500),
            force_tcp_fallback: false,
            expected_server_cert_sha256: None,
            connect_timeout: DEFAULT_CONNECT_TIMEOUT,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SenderEvent {
    Preempted { by_client_name: String },
    TerminatedByHost { reason: String },
    ForceIdrRequested,
    BitrateHint { target_kbps: u32 },
    Disconnected,
}

enum OutboundTcpFrame {
    Bye(String, oneshot::Sender<Result<(), SessionError>>),
    Control(Box<ControlMessage>),
    Media(Vec<u8>, bool),
}

impl OutboundTcpFrame {
    fn control(message: ControlMessage) -> Self {
        Self::Control(Box::new(message))
    }
}

type PendingReport = Arc<Mutex<Option<(u64, oneshot::Sender<ReceiverReport>)>>>;
type PendingPongSlot = Arc<Mutex<Option<(u64, oneshot::Sender<u64>)>>>;

pub struct SenderClient {
    display: watch::Receiver<Option<DisplayState>>,
    audio: Option<Mutex<AudioChannel>>,
    welcome: WelcomeInfo,
    transport_mode: TransportMode,
    server_cert_sha256: String,
    packetizer: Arc<Mutex<MediaPacketizer>>,
    tcp_tx: mpsc::Sender<OutboundTcpFrame>,
    udp_socket: Option<Arc<UdpSocket>>,
    udp_target: SocketAddr,
    pending_pong: PendingPongSlot,
    pending_report: PendingReport,
    counts: Arc<TxCounters>,
    pacer: std::sync::Mutex<BurstPacer>,
    recorder: Arc<crate::performance::Recorder>,
    event_tx: broadcast::Sender<SenderEvent>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

pub(crate) async fn connect_tls_client(
    tcp_addr: SocketAddr,
    expected_server_cert_sha256: Option<String>,
    connect_timeout: Duration,
) -> Result<(tokio_rustls::client::TlsStream<TcpStream>, String), SessionError> {
    let tcp_stream = timeout(connect_timeout, TcpStream::connect(tcp_addr))
        .await
        .map_err(|_| SessionError::Timeout)??;
    let _ = tcp_stream.set_nodelay(true);

    let has_expected = expected_server_cert_sha256
        .as_deref()
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    let (connector, observed_slot) = build_tls_connector(expected_server_cert_sha256)?;

    let tls_result = timeout(
        connect_timeout,
        connector.connect(tls_server_name(), tcp_stream),
    )
    .await
    .map_err(|_| SessionError::Timeout)?;

    match tls_result {
        Ok(tls_stream) => {
            let observed = observed_slot
                .lock()
                .ok()
                .and_then(|g| g.clone())
                .unwrap_or_default();
            Ok((tls_stream, observed))
        }
        Err(io_err) => {
            if has_expected {
                if let Some(observed) = observed_slot.lock().ok().and_then(|g| g.clone()) {
                    return Err(SessionError::TlsUntrusted {
                        server_cert_sha256: observed,
                    });
                }
            }
            Err(SessionError::Io(io_err))
        }
    }
}

// Count only large bursts spaced far enough apart to receive feedback.
// NACKs, forced recovery and socket errors work with diagnostics disabled.
#[derive(Default)]
struct BurstPacer {
    pressure: u64,
    last: Option<std::time::Instant>,
    level: i8,
}

impl BurstPacer {
    fn spacing(&mut self, packets: usize, pressure: u64, now: std::time::Instant) -> u64 {
        if pressure != self.pressure {
            self.pressure = pressure;
            self.level = -2;
            self.last = Some(now);
        }
        if packets < 512 {
            return 60;
        }
        if let Some(last) = self.last {
            let age = now.saturating_duration_since(last);
            if age > Duration::from_secs(15) {
                self.level = 0;
            } else if age >= Duration::from_millis(500) {
                self.level = (self.level + 1).min(4);
            }
        }
        self.last = Some(now);
        match self.level {
            -2 | -1 => 80,
            2 | 3 => 48,
            4 => 38,
            _ => 60,
        }
    }
}

// Pace against one clock per frame.
// A late wakeup consumes the next deadlines instead of adding a timer tick
// for every burst. Yield to other streams even when we're behind schedule.
fn udp_wait(idx: usize, elapsed: Duration, spacing: u64) -> Duration {
    if idx == 0 || !idx.is_multiple_of(24) {
        return Duration::ZERO;
    }
    Duration::from_micros(idx as u64 * spacing).saturating_sub(elapsed)
}

impl SenderClient {
    pub async fn connect(tcp_addr: SocketAddr, config: SenderConfig) -> Result<Self, SessionError> {
        let connect_timeout = if config.connect_timeout.is_zero() {
            DEFAULT_CONNECT_TIMEOUT
        } else {
            config.connect_timeout
        };
        let (mut stream, server_cert_sha256) = connect_tls_client(
            tcp_addr,
            config.expected_server_cert_sha256.clone(),
            connect_timeout,
        )
        .await?;

        timeout(
            connect_timeout,
            write_control_msg(
                &mut stream,
                &ControlMessage::Hello {
                    protocol_version: 1,
                    client_id: config.client_id,
                    client_name: config.client_name,
                    platform: config.platform,
                    supported_codecs: config.supported_codecs,
                    desired_mode: config.desired_mode,
                    width: config.width,
                    height: config.height,
                    fps: config.fps,
                    audio_enabled: config.audio_enabled,
                },
            ),
        )
        .await
        .map_err(|_| SessionError::Timeout)??;

        let mut resp = timeout(connect_timeout, read_control_msg(&mut stream))
            .await
            .map_err(|_| SessionError::Timeout)??;
        if let ControlMessage::Challenge {
            ref nonce,
            pin_required,
        } = resp
        {
            if pin_required {
                let pin = config
                    .pin
                    .as_deref()
                    .ok_or_else(|| SessionError::PinRequired {
                        challenge_nonce: nonce.clone(),
                        server_cert_sha256: server_cert_sha256.clone(),
                    })?;
                let pin_hmac =
                    compute_pin_hmac(nonce, pin).map_err(|_| SessionError::InvalidPinFormat)?;
                timeout(
                    connect_timeout,
                    write_control_msg(&mut stream, &ControlMessage::Auth { pin_hmac }),
                )
                .await
                .map_err(|_| SessionError::Timeout)??;
                resp = timeout(connect_timeout, read_control_msg(&mut stream))
                    .await
                    .map_err(|_| SessionError::Timeout)??;
            }
        }

        let (welcome, audio_ticket, display) = match resp {
            ControlMessage::Welcome {
                display,
                video_profile,
                audio_ticket,
                session_id,
                session_token,
                selected_codec,
                udp_media_port,
                initial_bitrate_kbps,
                grace_period_sec,
            } => (
                WelcomeInfo {
                    video_profile,
                    session_id,
                    session_token,
                    selected_codec,
                    udp_media_port,
                    initial_bitrate_kbps,
                    grace_period_sec,
                },
                audio_ticket,
                display,
            ),
            ControlMessage::Reject {
                code,
                reason,
                current_caster,
            } => {
                return Err(SessionError::Rejected {
                    code,
                    reason,
                    current_caster,
                    server_cert_sha256,
                });
            }
            other => {
                return Err(SessionError::UnexpectedMessage(format!("{other:?}")));
            }
        };

        Self::finish_setup(
            stream,
            tcp_addr,
            audio_ticket,
            display,
            welcome,
            server_cert_sha256,
            config.force_tcp_fallback,
            config.udp_probe_timeout,
        )
        .await
    }

    pub async fn resume(
        tcp_addr: SocketAddr,
        session_id: String,
        session_token: String,
        force_tcp_fallback: bool,
        udp_probe_timeout: Duration,
    ) -> Result<Self, SessionError> {
        Self::resume_with_options(
            tcp_addr,
            session_id,
            session_token,
            force_tcp_fallback,
            udp_probe_timeout,
            None,
            DEFAULT_CONNECT_TIMEOUT,
        )
        .await
    }

    pub async fn resume_with_options(
        tcp_addr: SocketAddr,
        session_id: String,
        session_token: String,
        force_tcp_fallback: bool,
        udp_probe_timeout: Duration,
        expected_server_cert_sha256: Option<String>,
        connect_timeout: Duration,
    ) -> Result<Self, SessionError> {
        let connect_timeout = if connect_timeout.is_zero() {
            DEFAULT_CONNECT_TIMEOUT
        } else {
            connect_timeout
        };
        let (mut stream, server_cert_sha256) =
            connect_tls_client(tcp_addr, expected_server_cert_sha256, connect_timeout).await?;

        timeout(
            connect_timeout,
            write_control_msg(
                &mut stream,
                &ControlMessage::ResumeSession {
                    session_id: session_id.clone(),
                    session_token: session_token.clone(),
                },
            ),
        )
        .await
        .map_err(|_| SessionError::Timeout)??;

        let (udp_media_port, audio_ticket, video_profile, display) =
            match timeout(connect_timeout, read_control_msg(&mut stream))
                .await
                .map_err(|_| SessionError::Timeout)??
            {
                ControlMessage::ResumeOk {
                    udp_media_port,
                    audio_ticket,
                    video_profile,
                    display,
                } => (udp_media_port, audio_ticket, video_profile, display),
                ControlMessage::Reject {
                    code,
                    reason,
                    current_caster,
                } => {
                    return Err(SessionError::Rejected {
                        code,
                        reason,
                        current_caster,
                        server_cert_sha256,
                    });
                }
                other => {
                    return Err(SessionError::UnexpectedMessage(format!("{other:?}")));
                }
            };

        let welcome = WelcomeInfo {
            video_profile,
            session_id,
            session_token,
            selected_codec: "h264".into(),
            udp_media_port,
            initial_bitrate_kbps: 40_000,
            grace_period_sec: 15,
        };

        Self::finish_setup(
            stream,
            tcp_addr,
            audio_ticket,
            display,
            welcome,
            server_cert_sha256,
            force_tcp_fallback,
            udp_probe_timeout,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn finish_setup(
        mut stream: tokio_rustls::client::TlsStream<TcpStream>,
        server_addr: SocketAddr,
        audio_ticket: Option<String>,
        display: Option<DisplayState>,
        welcome: WelcomeInfo,
        server_cert_sha256: String,
        force_tcp_fallback: bool,
        udp_probe_timeout: Duration,
    ) -> Result<Self, SessionError> {
        let server_ip = server_addr.ip();
        let udp_target = SocketAddr::new(server_ip, welcome.udp_media_port);
        let (transport_mode, udp_socket) = if force_tcp_fallback {
            (TransportMode::TcpFallback, None)
        } else {
            let bind_ip = match server_ip {
                IpAddr::V4(v4) if v4.is_loopback() => IpAddr::V4(Ipv4Addr::LOCALHOST),
                IpAddr::V4(_) => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
                IpAddr::V6(_) => IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED),
            };
            let sock = UdpSocket::bind(SocketAddr::new(bind_ip, 0)).await?;
            configure_udp_socket_buffers(&sock);
            if probe_udp(
                &sock,
                udp_target,
                &welcome.session_id,
                &welcome.session_token,
                udp_probe_timeout,
            )
            .await
            {
                (TransportMode::Udp, Some(Arc::new(sock)))
            } else {
                (TransportMode::TcpFallback, None)
            }
        };

        write_control_msg(
            &mut stream,
            &ControlMessage::StartStream {
                transport: transport_mode,
            },
        )
        .await?;

        let (mut reader, mut writer) = tokio::io::split(stream);
        let (tcp_tx, mut tcp_rx) = mpsc::channel::<OutboundTcpFrame>(256);
        let (event_tx, _) = broadcast::channel::<SenderEvent>(128);
        let packetizer = Arc::new(Mutex::new(MediaPacketizer::new()));
        let pending_pong: PendingPongSlot = Arc::new(Mutex::new(None));

        let mut tasks = Vec::new();

        let pending_report: PendingReport = Arc::new(Mutex::new(None));
        let counts = Arc::new(TxCounters::default());
        let writer_counts = counts.clone();
        // TCP writer task
        tasks.push(tokio::spawn(async move {
            while let Some(frame) = tcp_rx.recv().await {
                #[cfg(test)]
                if std::env::var_os("QS_REVIEW_SLOW_WRITER").is_some() {
                    tokio::time::sleep(Duration::from_millis(80)).await;
                }
                let res = match frame {
                    OutboundTcpFrame::Bye(reason, done) => {
                        let result =
                            write_control_msg(&mut writer, &ControlMessage::Bye { reason }).await;
                        let _ = done.send(result);
                        break;
                    }
                    OutboundTcpFrame::Control(msg) => write_control_msg(&mut writer, &msg).await,
                    OutboundTcpFrame::Media(bytes, retry) => {
                        let result = write_tcp_frame(&mut writer, TCP_CHANNEL_MEDIA, &bytes).await;
                        writer_counts.sent(bytes.len(), retry, result.is_ok());
                        result
                    }
                };
                if res.is_err() {
                    break;
                }
            }
        }));

        let (display_tx, display) = watch::channel(display.filter(DisplayState::valid));
        // TCP reader task
        {
            let event_tx = event_tx.clone();
            let pending_pong = Arc::clone(&pending_pong);
            let pending_report = pending_report.clone();
            let counts = counts.clone();
            let packetizer = Arc::clone(&packetizer);
            let tcp_tx_retransmit = tcp_tx.clone();
            tasks.push(tokio::spawn(async move {
                let mut was_preempted = false;
                let mut was_terminated = false;
                loop {
                    let Ok((channel, payload)) = read_tcp_frame(&mut reader).await else {
                        break;
                    };
                    if channel != TCP_CHANNEL_CONTROL {
                        continue;
                    }
                    let Ok(msg) = serde_json::from_slice::<ControlMessage>(&payload) else {
                        continue;
                    };
                    match msg {
                        ControlMessage::DisplayState(display) if !was_preempted && display.valid() => {
                            display_tx.send_replace(Some(display));
                        }
                        ControlMessage::DiagnosticsReport { id, report } => {
                            let mut pending = pending_report.lock().await;
                            if pending
                                .as_ref()
                                .is_some_and(|(expected, _)| *expected == id)
                            {
                                if let Some((_, tx)) = pending.take() {
                                    let _ = tx.send(*report);
                                }
                            }
                        }
                        ControlMessage::Pong { ts_us } => {
                            let mut guard = pending_pong.lock().await;
                            if let Some((expected, tx)) = guard.take() {
                                if expected == ts_us {
                                    let _ = tx.send(now_us().saturating_sub(ts_us));
                                }
                            }
                        }
                        ControlMessage::Preempted { by_client_name } => {
                            display_tx.send_replace(None);
                            was_preempted = true;
                            let _ = event_tx.send(SenderEvent::Preempted { by_client_name });
                        }
                        ControlMessage::Bye { reason } => {
                            display_tx.send_replace(None);
                            was_terminated = true;
                            if !was_preempted {
                                let _ = event_tx.send(SenderEvent::TerminatedByHost { reason });
                            }
                            break;
                        }
                        ControlMessage::ForceIdr {} => {
                            counts.signal_pressure();
                            let _ = event_tx.send(SenderEvent::ForceIdrRequested);
                        }
                        ControlMessage::BitrateHint { target_kbps } => {
                            let _ = event_tx.send(SenderEvent::BitrateHint { target_kbps });
                        }
                        ControlMessage::Nack { seq_nums } => {
                            let resp = {
                                let guard = packetizer.lock().await;
                                guard.handle_nack(&seq_nums)
                            };
                            counts.nack(seq_nums.len(), resp.packets.len());
                            for pkt in resp.packets {
                                if tcp_tx_retransmit
                                    .try_send(OutboundTcpFrame::Media(pkt, true))
                                    .is_err()
                                {
                                    counts.sent(0, true, false);
                                }
                            }
                            if resp.force_idr {
                                let _ = event_tx.send(SenderEvent::ForceIdrRequested);
                            }
                        }
                        _ => {}
                    }
                }
                if !was_preempted && !was_terminated {
                    display_tx.send_replace(None);
                    let _ = event_tx.send(SenderEvent::Disconnected);
                }
            }));
        }

        // UDP NACK reader task when using UDP
        if let Some(sock) = &udp_socket {
            let counts = counts.clone();
            let sock = Arc::clone(sock);
            let packetizer = Arc::clone(&packetizer);
            let event_tx = event_tx.clone();
            tasks.push(tokio::spawn(async move {
                let mut buf = [0u8; 2048];
                while let Ok((len, _peer)) = sock.recv_from(&mut buf).await {
                    if let Ok(seqs) = parse_nack_packet(&buf[..len]) {
                        let resp = {
                            let guard = packetizer.lock().await;
                            guard.handle_nack(&seqs)
                        };
                        counts.nack(seqs.len(), resp.packets.len());
                        for pkt in resp.packets {
                            counts.sent(
                                pkt.len(),
                                true,
                                sock.send_to(&pkt, udp_target).await.is_ok(),
                            );
                        }
                        if resp.force_idr {
                            let _ = event_tx.send(SenderEvent::ForceIdrRequested);
                        }
                    }
                }
            }));
        }

        let recorder = Arc::new(crate::performance::Recorder::default());
        if let Some(dir) = crate::performance::log_dir() {
            let recorder = recorder.clone();
            let counts = counts.clone();
            let channel = tcp_tx.clone();
            let pending = pending_report.clone();
            tasks.push(tokio::spawn(async move {
                use crate::performance::{append, opted_in, Window};
                let mut tick = tokio::time::interval(Duration::from_secs(1));
                tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                let mut window: Option<Window> = None;
                loop {
                    tick.tick().await;
                    let path = dir.clone();
                    let enabled = tokio::task::spawn_blocking(move || opted_in(&path))
                        .await
                        .unwrap_or(false);
                    recorder.set_enabled(enabled);
                    if !enabled {
                        window = None;
                        continue;
                    }
                    let Some(w) = window.as_mut() else {
                        window = Some(Window::new(counts.snapshot()));
                        continue;
                    };
                    let start = std::time::Instant::now();
                    let report = Self::probe(&channel, &pending, rand::random()).await;
                    let row = w.row(
                        &recorder,
                        transport_mode,
                        counts.snapshot(),
                        report,
                        start,
                        start.elapsed(),
                    );
                    let path = dir.clone();
                    let _ = tokio::task::spawn_blocking(move || append(&path, row)).await;
                }
            }));
        }
        Ok(Self {
            display,
            audio: audio_ticket.map(|ticket| Mutex::new(AudioChannel::new(server_addr, ticket))),
            recorder,
            pacer: Default::default(),
            welcome,
            transport_mode,
            server_cert_sha256,
            packetizer,
            tcp_tx,
            udp_socket,
            udp_target,
            pending_pong,
            pending_report,
            counts,
            event_tx,
            tasks,
        })
    }

    pub fn welcome(&self) -> &WelcomeInfo {
        &self.welcome
    }

    pub fn transport_mode(&self) -> TransportMode {
        self.transport_mode
    }

    pub fn server_cert_sha256(&self) -> &str {
        &self.server_cert_sha256
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<SenderEvent> {
        self.event_tx.subscribe()
    }

    pub async fn send_video_frame(
        &self,
        frame_id: u32,
        pts_ms: u32,
        is_keyframe: bool,
        is_codec_config: bool,
        payload: &[u8],
    ) -> Result<(), SessionError> {
        self.send_video_frame_with_encoder(
            frame_id,
            pts_ms,
            is_keyframe,
            is_codec_config,
            EncoderKind::Unknown,
            payload,
        )
        .await
    }

    pub async fn send_video_frame_with_encoder(
        &self,
        frame_id: u32,
        pts_ms: u32,
        is_keyframe: bool,
        is_codec_config: bool,
        encoder: EncoderKind,
        payload: &[u8],
    ) -> Result<(), SessionError> {
        self.send_timed_video(
            frame_id,
            pts_ms,
            is_keyframe,
            is_codec_config,
            encoder,
            Default::default(),
            payload,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_timed_video(
        &self,
        frame_id: u32,
        pts_ms: u32,
        is_keyframe: bool,
        is_codec_config: bool,
        encoder: EncoderKind,
        timing: crate::performance::FrameTiming,
        payload: &[u8],
    ) -> Result<(), SessionError> {
        let start = std::time::Instant::now();
        let packets = {
            let mut guard = self.packetizer.lock().await;
            guard.packetize_video_with_encoder(
                frame_id,
                pts_ms,
                is_keyframe,
                is_codec_config,
                encoder,
                payload,
            )?
        };
        let (pace_us, spacing_us) = self.send_media_packets(packets).await?;
        if !is_codec_config {
            self.recorder.record(crate::performance::Frame {
                frame_id,
                pts_ms,
                encoder,
                timing,
                bytes: payload.len(),
                keyframe: is_keyframe,
                pace_us,
                start,
                spacing_us,
                send_us: start.elapsed().as_micros() as u64,
            });
        }
        Ok(())
    }

    pub async fn send_audio_frame(
        &self,
        frame_id: u32,
        pts_ms: u32,
        payload: &[u8],
    ) -> Result<(), SessionError> {
        if let Some(channel) = &self.audio {
            if let Some(sent) = channel
                .lock()
                .await
                .send(&self.server_cert_sha256, frame_id, pts_ms, payload)
                .await
            {
                for size in sent {
                    self.counts.sent(size, false, true);
                }
                return Ok(());
            }
        }
        // Compatibility with previous receivers or a blocked audio connection.
        let packets = {
            let mut guard = self.packetizer.lock().await;
            guard.packetize_audio(frame_id, pts_ms, payload)?
        };
        self.send_media_packets(packets).await.map(|_| ())
    }

    async fn send_media_packets(&self, packets: Vec<Vec<u8>>) -> Result<(u64, u64), SessionError> {
        let mut pace_us = 0;
        let mut spacing = 0;
        match (&self.udp_socket, self.transport_mode) {
            (Some(sock), TransportMode::Udp) => {
                let pace_burst = !self.udp_target.ip().is_loopback() && packets.len() > 24;
                let pressure = self.counts.pressure();
                if pace_burst {
                    spacing = self.pacer.lock().unwrap().spacing(
                        packets.len(),
                        pressure,
                        std::time::Instant::now(),
                    );
                }
                let mut epoch = (0, std::time::Instant::now());
                for (idx, pkt) in packets.into_iter().enumerate() {
                    if pace_burst && idx > 0 && idx % 24 == 0 {
                        let before = std::time::Instant::now();
                        if spacing < 80 && pressure != self.counts.pressure() {
                            // Avoid a deadline jump halfway through a frame. Slow the remaining packets only.
                            spacing = 80;
                            epoch = (idx, before);
                        }
                        let wait = udp_wait(idx - epoch.0, before.duration_since(epoch.1), spacing);
                        if wait.is_zero() {
                            tokio::task::yield_now().await;
                        } else {
                            tokio::time::sleep(wait).await;
                        }
                        pace_us += before.elapsed().as_micros() as u64;
                    }
                    let result = sock.send_to(&pkt, self.udp_target).await;
                    self.counts.sent(pkt.len(), false, result.is_ok());
                    result?;
                }
            }
            _ => {
                for pkt in packets {
                    self.tcp_tx
                        .send(OutboundTcpFrame::Media(pkt, false))
                        .await
                        .map_err(|_| SessionError::Closed)?;
                }
            }
        }
        Ok((pace_us, spacing))
    }

    pub async fn switch_mode(
        &self,
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
    ) -> Result<(), SessionError> {
        self.tcp_tx
            .send(OutboundTcpFrame::control(ControlMessage::SwitchMode {
                mode,
                width,
                height,
                fps,
            }))
            .await
            .map_err(|_| SessionError::Closed)
    }

    /// Send only on changes. The receiver must explicitly advertise support.
    pub async fn set_video_profile(
        &self,
        quality: &str,
        bitrate_mode: &str,
        target_kbps: u32,
        fps: u32,
    ) -> Result<(), SessionError> {
        let profile = VideoProfile {
            quality: quality.into(),
            bitrate_mode: bitrate_mode.into(),
            target_kbps,
            fps,
        };
        if !profile.valid() {
            return Err(SessionError::UnexpectedMessage(
                "invalid video profile".into(),
            ));
        }
        if !self.welcome.video_profile {
            return Ok(());
        }
        self.tcp_tx
            .send(OutboundTcpFrame::control(ControlMessage::VideoProfile(
                profile,
            )))
            .await
            .map_err(|_| SessionError::Closed)
    }

    pub async fn set_audio_quality(&self, hz: u32) -> bool {
        if !matches!(hz, 16000 | 24000 | 32000 | 48000) {
            return false;
        }
        if let Some(channel) = &self.audio {
            channel.lock().await.set_quality(hz);
        }
        true
    }

    pub async fn set_audio(&self, enabled: bool) -> Result<(), SessionError> {
        if !enabled {
            if let Some(audio) = &self.audio {
                audio.lock().await.disconnect();
            }
        }
        self.tcp_tx
            .send(OutboundTcpFrame::control(ControlMessage::SetAudio {
                enabled,
            }))
            .await
            .map_err(|_| SessionError::Closed)
    }

    pub fn transmission(&self) -> Transmission {
        self.counts.snapshot()
    }

    /// Nonblocking enqueue, separate from PING. Older receivers ignore the request.
    pub async fn diagnostics_probe(&self, id: u64) -> Option<ReceiverReport> {
        Self::probe(&self.tcp_tx, &self.pending_report, id).await
    }

    async fn probe(
        channel: &mpsc::Sender<OutboundTcpFrame>,
        pending: &PendingReport,
        id: u64,
    ) -> Option<ReceiverReport> {
        let (tx, rx) = oneshot::channel();
        *pending.lock().await = Some((id, tx));
        channel
            .try_send(OutboundTcpFrame::control(
                ControlMessage::DiagnosticsProbe { id },
            ))
            .ok()?;
        timeout(Duration::from_millis(600), rx).await.ok()?.ok()
    }

    pub async fn ping(&self) -> Result<u64, SessionError> {
        let ts_us = now_us();
        let (tx, rx) = oneshot::channel();
        {
            let mut guard = self.pending_pong.lock().await;
            *guard = Some((ts_us, tx));
        }
        self.tcp_tx
            .send(OutboundTcpFrame::control(ControlMessage::Ping { ts_us }))
            .await
            .map_err(|_| SessionError::Closed)?;
        timeout(Duration::from_secs(2), rx)
            .await
            .map_err(|_| SessionError::Timeout)?
            .map_err(|_| SessionError::Closed)
    }

    /// Sends `ControlMessage::Bye` and aborts all internal TCP/UDP background tasks without
    /// requiring unique ownership (`&self` works safely behind `Arc<SenderClient>`).
    pub async fn send_bye_and_shutdown(&self, reason: &str) -> Result<(), SessionError> {
        let (done, written) = oneshot::channel();
        let result = timeout(Duration::from_millis(500), async {
            self.tcp_tx
                .send(OutboundTcpFrame::Bye(reason.to_owned(), done))
                .await
                .map_err(|_| SessionError::Closed)?;
            written.await.map_err(|_| SessionError::Closed)?
        })
        .await;
        self.shutdown_abruptly();
        result.map_err(|_| SessionError::Timeout)?
    }

    /// Immediately aborts all internal TCP/UDP background tasks, closing the underlying socket.
    pub fn shutdown_abruptly(&self) {
        for task in &self.tasks {
            task.abort();
        }
    }

    pub async fn bye(self, reason: &str) -> Result<(), SessionError> {
        self.send_bye_and_shutdown(reason).await
    }

    pub fn drop_abruptly(self) {
        self.shutdown_abruptly();
    }
}

impl Drop for SenderClient {
    fn drop(&mut self) {
        self.shutdown_abruptly();
    }
}

async fn probe_udp(
    sock: &UdpSocket,
    target: SocketAddr,
    session_id: &str,
    session_token: &str,
    total_timeout: Duration,
) -> bool {
    let probe = make_authenticated_probe_packet(1, 0, session_id, session_token);
    let mut buf = [0u8; 64];
    let deadline = tokio::time::Instant::now() + total_timeout;

    while tokio::time::Instant::now() < deadline {
        if sock.send_to(&probe, target).await.is_err() {
            return false;
        }
        let step = Duration::from_millis(80)
            .min(deadline.saturating_duration_since(tokio::time::Instant::now()));
        if step.is_zero() {
            break;
        }
        if let Ok(Ok((len, _))) = timeout(step, sock.recv_from(&mut buf)).await {
            if len >= MEDIA_HEADER_LEN
                && verify_authenticated_probe_packet(&buf[..len], session_id, session_token)
            {
                return true;
            }
        }
    }
    false
}

#[cfg(unix)]
fn configure_udp_socket_buffers(sock: &UdpSocket) {
    use std::os::fd::AsRawFd;

    let fd = sock.as_raw_fd();
    let candidates: [libc::c_int; 4] = [4 * 1024 * 1024, 2 * 1024 * 1024, 1_310_720, 1024 * 1024];
    for opt in [libc::SO_RCVBUF, libc::SO_SNDBUF] {
        for &size in &candidates {
            let rc = unsafe {
                libc::setsockopt(
                    fd,
                    libc::SOL_SOCKET,
                    opt,
                    (&size as *const libc::c_int).cast::<libc::c_void>(),
                    std::mem::size_of::<libc::c_int>() as libc::socklen_t,
                )
            };
            if rc == 0 {
                break;
            }
        }
    }
}

#[cfg(not(unix))]
fn configure_udp_socket_buffers(_sock: &UdpSocket) {}

#[cfg(test)]
mod stats_tests {
    use super::*;

    #[tokio::test]
    async fn audio_channel_has_session_scope_and_legacy_fallback() {
        let server = ReceiverServer::start(ReceiverConfig {
            tcp_bind: "127.0.0.1:0".parse().unwrap(),
            udp_bind: "127.0.0.1:0".parse().unwrap(),
            ..Default::default()
        })
        .await
        .unwrap();
        let addr = server.tcp_addr();
        let mut events = server.subscribe_events();
        let mut sender = SenderClient::connect(addr, SenderConfig::default())
            .await
            .unwrap();
        let sid = sender.welcome.session_id.clone();
        let token = sender.welcome.session_token.clone();
        let cert = sender.server_cert_sha256.clone();
        let first_ticket = server
            .state
            .lock()
            .await
            .active
            .as_ref()
            .unwrap()
            .audio_ticket
            .clone();
        // Failed attachment must not displace an active sender.
        let mut stale = AudioChannel::new(addr, "invalid".into());
        assert!(stale.send(&cert, 1, 10, &[0; 4]).await.is_none());
        async fn received(rx: &mut broadcast::Receiver<ReceiverEvent>) -> u32 {
            loop {
                if let ReceiverEvent::AudioFrame(frame) = rx.recv().await.unwrap() {
                    break frame.frame_id;
                }
            }
        }
        let separate = sender.audio.take();
        sender.send_audio_frame(2, 20, &[2; 4]).await.unwrap();
        assert_eq!(
            timeout(Duration::from_secs(1), received(&mut events))
                .await
                .unwrap(),
            2
        );
        let shared = server.session_stats().await.unwrap();
        assert_eq!(shared.audio.audio_transport, "shared");
        assert!(shared.video_sender.is_some());
        assert_eq!(shared.audio.audio_sender, shared.video_sender);
        assert_eq!(shared.audio.audio_receiver, shared.video_receiver);
        assert_eq!(shared.audio.audio_target_kbps, 1536);
        sender.audio = separate;
        sender.send_audio_frame(3, 30, &[3; 4]).await.unwrap();
        assert_eq!(
            timeout(Duration::from_secs(1), received(&mut events))
                .await
                .unwrap(),
            3
        );
        let independent = server.session_stats().await.unwrap();
        assert_eq!(independent.audio.audio_transport, "tls");
        assert_ne!(independent.audio.audio_sender, shared.audio.audio_sender);
        assert_eq!(independent.audio.audio_receiver, Some(addr));
        sender.set_audio(false).await.unwrap();
        sender.ping().await.unwrap();
        assert!(server
            .state
            .lock()
            .await
            .active
            .as_ref()
            .unwrap()
            .audio_cancel
            .is_none());
        sender.set_audio(true).await.unwrap();
        sender.ping().await.unwrap();
        sender.send_audio_frame(4, 40, &[4; 4]).await.unwrap();
        assert_eq!(
            timeout(Duration::from_secs(1), received(&mut events))
                .await
                .unwrap(),
            4
        );
        sender.drop_abruptly();
        let resumed = SenderClient::resume(addr, sid, token, true, Duration::from_millis(200))
            .await
            .unwrap();
        let mut old = AudioChannel::new(addr, first_ticket);
        assert!(old.send(&cert, 5, 50, &[5; 4]).await.is_none());
        resumed.send_audio_frame(6, 60, &[6; 4]).await.unwrap();
        assert_eq!(
            timeout(Duration::from_secs(1), received(&mut events))
                .await
                .unwrap(),
            6
        );
        resumed.bye("done").await.unwrap();
        server.shutdown().await;
    }

    #[tokio::test]
    async fn audio_does_not_wait_for_video_queue_or_packetizer() {
        for force_tcp_fallback in [true, false] {
            let receiver = ReceiverServer::start(ReceiverConfig {
                tcp_bind: "127.0.0.1:0".parse().unwrap(),
                udp_bind: "127.0.0.1:0".parse().unwrap(),
                ..Default::default()
            })
            .await
            .unwrap();
            let mut events = receiver.subscribe_events();
            let mut sender = SenderClient::connect(
                receiver.tcp_addr(),
                SenderConfig {
                    force_tcp_fallback,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
            // Hold both possible bottlenecks for the entire audio transfer.
            let (blocked, _unread) = mpsc::channel(1);
            blocked
                .try_send(OutboundTcpFrame::Media(vec![0], false))
                .unwrap();
            let original = std::mem::replace(&mut sender.tcp_tx, blocked);
            let video = sender.packetizer.lock().await;
            timeout(Duration::from_secs(1), async {
                for id in 0..30 {
                    let data = vec![id as u8; 1920];
                    sender.send_audio_frame(id, id * 10, &data).await.unwrap();
                    loop {
                        if let ReceiverEvent::AudioFrame(frame) = events.recv().await.unwrap() {
                            assert_eq!((frame.frame_id, frame.data.len()), (id, data.len()));
                            break;
                        }
                    }
                }
            })
            .await
            .expect("audio was blocked by video");
            let stats = serde_json::to_value(receiver.session_stats().await.unwrap()).unwrap();
            assert_eq!(stats["audio_transport"], "udp");
            assert_eq!(stats["audio_codec"], "opus");
            assert_eq!(stats["rx_audio_wire_frames"], 30);
            assert!(stats["rx_audio_wire_bytes"].as_u64().unwrap() < 30 * 450);
            drop(video);
            sender.tcp_tx = original;
            sender.bye("test").await.unwrap();
            receiver.shutdown().await;
        }
    }

    #[tokio::test]
    #[ignore = "run alone with QS_REVIEW_FAIL_WELCOME=1"]
    async fn review_failed_welcome_releases_receiver() {
        let receiver = ReceiverServer::start(ReceiverConfig {
            tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            grace_period: Duration::from_millis(100),
            ..Default::default()
        })
        .await
        .unwrap();
        assert!(
            SenderClient::connect(receiver.tcp_addr(), SenderConfig::default())
                .await
                .is_err()
        );
        tokio::time::sleep(Duration::from_millis(350)).await;
        let occupied = receiver.session_stats().await.is_some();
        receiver.shutdown().await;
        assert!(!occupied, "failed WELCOME left the receiver occupied");
    }

    #[test]
    fn vmware_clean_bursts_leave_room_for_the_next_frame() {
        let mut elapsed = Duration::ZERO;
        // Replay a 2.06 MB IDR with timer coalescing on the sender.
        let mut pacer = BurstPacer::default();
        let start = std::time::Instant::now();
        let samples: Vec<_> = (0..5)
            .map(|n| pacer.spacing(1720, 0, start + Duration::from_secs(n)))
            .collect();
        assert_eq!(samples, [60, 60, 48, 48, 38]);
        assert_eq!(pacer.spacing(1720, 1, start + Duration::from_secs(5)), 80);
        assert_eq!(pacer.spacing(32, 1, start + Duration::from_secs(6)), 60);
        assert_eq!(pacer.spacing(1720, 1, start + Duration::from_secs(22)), 60);
        for i in 0..1720 {
            let wait = udp_wait(i, elapsed, samples[4]);
            if !wait.is_zero() {
                elapsed += wait.max(Duration::from_millis(2));
            }
        }
        assert!(
            elapsed < Duration::from_millis(80),
            "IDR pacing took {elapsed:?}"
        );
    }

    #[test]
    fn large_frame_waits_do_not_accumulate_timer_overshoot() {
        // 2.4 MB, 2,000 datagrams. Model the same late timer wakeups on every run.
        let mut elapsed = Duration::ZERO;
        for index in 0..2000 {
            let wait = udp_wait(index, elapsed, 60);
            if !wait.is_zero() {
                elapsed += wait.max(Duration::from_millis(16));
            }
        }
        assert!(elapsed >= Duration::from_millis(80), "unpaced burst");
        assert!(elapsed < Duration::from_millis(200), "{elapsed:?}");
    }

    #[tokio::test]
    async fn encoder_tracks_fallback_and_legacy_senders_over_udp_and_tcp() {
        for tcp in [false, true] {
            let receiver = ReceiverServer::start(ReceiverConfig {
                tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
                udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
                ..Default::default()
            })
            .await
            .unwrap();
            let sender = SenderClient::connect(
                receiver.tcp_addr(),
                SenderConfig {
                    force_tcp_fallback: tcp,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
            let mut events = receiver.subscribe_events();
            let sid = sender.welcome().session_id.clone();
            assert!(
                !receiver
                    .update_decoder_sample("wrong", DecoderSample::default())
                    .await
            );
            assert!(
                receiver
                    .update_decoder_sample(
                        &sid,
                        DecoderSample {
                            released: 12,
                            dropped: 2,
                            ..Default::default()
                        }
                    )
                    .await
            );
            assert_eq!(
                receiver.session_stats().await.unwrap().encoder,
                EncoderKind::Unknown
            );
            for (id, kind, label) in [
                (1, EncoderKind::Hardware, "hardware"),
                (2, EncoderKind::Software, "software"),
                (3, EncoderKind::Unknown, "unknown"),
            ] {
                if kind == EncoderKind::Unknown {
                    sender
                        .send_video_frame(id, id * 16, true, false, &[1])
                        .await
                        .unwrap();
                } else {
                    sender
                        .send_video_frame_with_encoder(id, id * 16, true, false, kind, &[1])
                        .await
                        .unwrap();
                }
                timeout(Duration::from_secs(2), async {
                    while !matches!(events.recv().await.unwrap(), ReceiverEvent::VideoFrame(_)) {}
                })
                .await
                .unwrap();
                let stats = receiver.session_stats().await.unwrap();
                assert_eq!(stats.transport, if tcp { "tcp_fallback" } else { "udp" });
                assert_eq!(serde_json::to_value(&stats).unwrap()["encoder"], label);
            }
            let report = sender.diagnostics_probe(10).await.unwrap();
            assert_eq!(report.decoder.released, 12);
            assert_eq!(report.decoder.dropped, 2);
            assert_eq!(report.media.packets, 3);
            assert_eq!(report.media.bytes, sender.transmission().bytes);
            assert_eq!(report.media.packets, sender.transmission().packets);
            assert!(!serde_json::to_string(&report).unwrap().contains(&sid));
            let _ = sender.bye("done").await;
            receiver.shutdown().await;
        }
    }

    #[tokio::test]
    async fn video_profile_matches_tcp_session_and_clears_on_resume() {
        let server = ReceiverServer::start(ReceiverConfig {
            tcp_bind: "127.0.0.1:0".parse().unwrap(),
            udp_bind: "0.0.0.0:0".parse().unwrap(),
            max_bitrate_kbps: 48000,
            ..Default::default()
        })
        .await
        .unwrap();
        let addr = server.tcp_addr();
        let mut sender = SenderClient::connect(
            addr,
            SenderConfig {
                force_tcp_fallback: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
        let sid = sender.welcome.session_id.clone();
        let token = sender.welcome.session_token.clone();
        sender
            .set_video_profile("hd", "abr", 36000, 60)
            .await
            .unwrap();
        sender.ping().await.unwrap();
        let json = serde_json::to_value(server.session_stats().await.unwrap()).unwrap();
        assert_eq!(json["video_quality"], "hd");
        assert_eq!(json["video_bitrate_mode"], "abr");
        assert_eq!(json["video_target_kbps"], 36000);
        assert_eq!(json["video_fps"], 60);
        assert_eq!(json["video_limit_kbps"], 48000);
        assert_eq!(json["video_receiver"], addr.to_string());
        assert!(json["video_sender"]
            .as_str()
            .unwrap()
            .starts_with("127.0.0.1:"));
        assert!(sender
            .set_video_profile("private-name", "cbr", 1000, 30)
            .await
            .is_err());
        sender.welcome.video_profile = false; // Old receivers do not advertise this extension.
        sender
            .set_video_profile("smooth", "vbr", 1000, 30)
            .await
            .unwrap();
        sender.ping().await.unwrap();
        assert_eq!(
            server.session_stats().await.unwrap().video_target_kbps,
            Some(36000)
        );
        sender.drop_abruptly();
        let resumed = SenderClient::resume(addr, sid, token, false, Duration::from_millis(200))
            .await
            .unwrap();
        resumed.ping().await.unwrap();
        let stats = server.session_stats().await.unwrap();
        assert!(stats.video_target_kbps.is_none());
        assert_eq!(
            stats.video_receiver,
            Some(SocketAddr::new(addr.ip(), server.udp_addr().port()))
        );
        resumed
            .set_video_profile("original", "cbr", 44000, 30)
            .await
            .unwrap();
        resumed.ping().await.unwrap();
        let stats = server.session_stats().await.unwrap();
        assert_eq!(stats.video_target_kbps, Some(44000));
        assert_eq!(stats.video_quality.as_deref(), Some("original"));
        assert_eq!(stats.video_bitrate_mode.as_deref(), Some("cbr"));
        resumed.bye("done").await.unwrap();
        server.shutdown().await;
    }

    #[tokio::test]
    async fn receiver_session_stats_tracks_client_ip_platform_transport_and_rx_bytes() {
        let receiver = ReceiverServer::start(ReceiverConfig {
            tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            ..Default::default()
        })
        .await
        .expect("receiver start");

        assert!(receiver.session_stats().await.is_none());

        let cfg = SenderConfig {
            client_name: "Test-Win-PC".into(),
            platform: "windows".into(),
            desired_mode: CastMode::Extend,
            width: 2560,
            height: 1440,
            fps: 60,
            ..Default::default()
        };
        let sender = SenderClient::connect(receiver.tcp_addr(), cfg)
            .await
            .expect("sender connect");

        let payload = vec![0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21];
        sender
            .send_video_frame(1, 16, true, false, &payload)
            .await
            .expect("send video frame");

        let mut stats = None;
        for _ in 0..40 {
            if let Some(s) = receiver.session_stats().await {
                if s.rx_video_frames >= 1 {
                    stats = Some(s);
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let stats = stats.expect("expected active receiver session stats with video frame");
        let json = serde_json::to_value(&stats).unwrap();
        let udp_source = sender
            .udp_socket
            .as_ref()
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        assert_eq!(json["video_sender"], format!("127.0.0.1:{udp_source}"));
        assert_eq!(json["video_receiver"], receiver.udp_addr().to_string());
        assert!(json["audio_sender"].is_null());
        assert_eq!(json["video_limit_kbps"], 40000);
        assert!(json["video_target_kbps"].is_null());
        assert_eq!(stats.client_name, "Test-Win-PC");
        assert_eq!(stats.client_platform, "windows");
        assert_eq!(stats.client_ip, "127.0.0.1");
        assert_eq!(stats.mode, "extend");
        assert_eq!(stats.width, 2560);
        assert_eq!(stats.height, 1440);
        assert!(stats.transport == "udp" || stats.transport == "tcp_fallback");
        assert!(stats.rx_video_bytes >= payload.len() as u64);
        assert!(stats.rx_video_frames >= 1);

        let _ = sender.bye("done").await;
        receiver.shutdown().await;
    }

    #[tokio::test]
    async fn arc_sender_send_bye_and_shutdown_ends_session_immediately_without_grace() {
        let receiver = ReceiverServer::start(ReceiverConfig {
            tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            grace_period: Duration::from_secs(15),
            ..Default::default()
        })
        .await
        .expect("receiver start");
        let mut events = receiver.subscribe_events();

        let sender = Arc::new(
            SenderClient::connect(receiver.tcp_addr(), SenderConfig::default())
                .await
                .expect("sender connect"),
        );
        // Simulate a background ping task still holding an Arc clone during disconnect!
        let _second_ref = Arc::clone(&sender);

        sender
            .send_bye_and_shutdown("user_disconnect")
            .await
            .expect("send bye");

        let mut saw_ended = false;
        let mut saw_grace = false;
        let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Ok(ev)) = timeout(Duration::from_millis(50), events.recv()).await {
                match ev {
                    ReceiverEvent::ReconnectGraceStarted { .. } => saw_grace = true,
                    ReceiverEvent::SessionEnded { .. } => {
                        saw_ended = true;
                        break;
                    }
                    _ => {}
                }
            }
        }
        assert!(
            saw_ended,
            "expected immediate SessionEnded on ReceiverServer"
        );
        assert!(
            !saw_grace,
            "explicit BYE must NOT enter reconnect grace window"
        );
        assert!(receiver.session_stats().await.is_none());

        receiver.shutdown().await;
    }

    #[tokio::test]
    async fn dropping_sender_aborts_background_tasks_and_closes_tcp() {
        let receiver = ReceiverServer::start(ReceiverConfig {
            tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
            grace_period: Duration::from_millis(100),
            ..Default::default()
        })
        .await
        .expect("receiver start");
        let mut events = receiver.subscribe_events();

        {
            let _sender = SenderClient::connect(receiver.tcp_addr(), SenderConfig::default())
                .await
                .expect("sender connect");
            // Dropped without calling bye()
        }

        let mut saw_grace_or_end = false;
        let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Ok(ev)) = timeout(Duration::from_millis(50), events.recv()).await {
                if matches!(
                    ev,
                    ReceiverEvent::ReconnectGraceStarted { .. }
                        | ReceiverEvent::SessionEnded { .. }
                ) {
                    saw_grace_or_end = true;
                    break;
                }
            }
        }
        assert!(
            saw_grace_or_end,
            "dropping SenderClient must close TCP immediately instead of leaking ESTABLISHED tasks"
        );
        receiver.shutdown().await;
    }
}
