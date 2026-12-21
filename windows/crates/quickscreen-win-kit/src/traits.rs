use std::fmt;
use std::sync::Arc;

use async_trait::async_trait;
pub use quickscreen_core::media::EncoderKind;
pub use quickscreen_core::performance::FrameTiming;
use thiserror::Error;

use crate::models::{
    AudioCaptureScope, CastMode, DiscoveredDevice, PhysicalDisplayInfo, ShareableWindowInfo,
    StreamQualityTier, VddDriverStatus, VideoCodec, VirtualDisplayPreset,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VirtualDisplayHandle {
    pub display_id: u32,
    pub serial_number: u32,
    pub device_id: String,
    pub preset: VirtualDisplayPreset,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncodedVideoFrame {
    pub frame_id: u32,
    pub pts_ms: u32,
    pub is_keyframe: bool,
    pub is_codec_config: bool,
    pub encoder: EncoderKind,
    pub timing: FrameTiming,
    pub encoded_at: Option<std::time::Instant>,
    pub codec: VideoCodec,
    pub annex_b_data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncodedAudioPacket {
    pub pts_ms: u32,
    pub sample_rate: u32,
    pub channels: u16,
    pub payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoCaptureConfig {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub codec: VideoCodec,
    pub quality_tier: StreamQualityTier,
    pub bitrate_kbps: u32,
}

/// Effective encoder target. This is independent of measured network traffic.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DirectVideoProfile {
    pub tier: StreamQualityTier,
    pub bitrate_mode: &'static str,
    pub target_kbps: u32,
    pub fps: u32,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct VideoRateReadback {
    pub bitrate_mode: Option<&'static str>,
    pub target_kbps: Option<u32>,
}

pub enum CaptureTarget {
    Display {
        id: u32,
        preserves_aspect_ratio: bool,
        require_secondary: bool,
    },
    Window {
        id: u64,
        on_closed: Arc<dyn Fn() + Send + Sync>,
    },
}

impl fmt::Debug for CaptureTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Display {
                id,
                preserves_aspect_ratio,
                require_secondary,
            } => f
                .debug_struct("Display")
                .field("id", id)
                .field("require_secondary", require_secondary)
                .field("preserves_aspect_ratio", preserves_aspect_ratio)
                .finish(),
            Self::Window { id, .. } => f.debug_struct("Window").field("id", id).finish(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum VirtualDisplayError {
    #[error("虚拟副屏驱动尚未就绪，请点击「安装或修复虚拟副屏驱动」，或切换至镜像或窗口共享。")]
    DriverNotInstalled,
    #[error("虚拟副屏驱动错误：{0}")]
    DriverError(String),
    #[error("切换显示器 16:9 模式失败：{0}")]
    DisplayModeChangeFailed(String),
    #[error("目标显示器（ID {0}）不可用")]
    DisplayNotFound(u32),
    #[error("启动虚拟副屏驱动安装程序失败：{0}")]
    InstallLaunchFailed(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum CaptureBackendError {
    #[error("画面采集初始化失败：{0}")]
    InitializationFailed(String),
    #[error("目标显示器或应用窗口不可用：{0}")]
    TargetUnavailable(String),
    #[error("视频编码器不可用：{0}")]
    EncoderUnavailable(String),
    #[error("不支持当前采集模式：{0}")]
    Unsupported(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum AudioBackendError {
    #[error("当前 Windows 版本不支持按应用隔离音频（需 Windows 10 20348+ 或 Windows 11），已保持静音投屏以保护隐私")]
    ProcessLoopbackUnsupported,
    #[error("音频采集初始化失败：{0}")]
    InitializationFailed(String),
    #[error("本机静音控制失败：{0}")]
    MuteControlFailed(String),
}

pub type VideoFrameCallback = Arc<dyn Fn(EncodedVideoFrame) + Send + Sync>;
pub type AudioPacketCallback = Arc<dyn Fn(EncodedAudioPacket) + Send + Sync>;

#[async_trait]
pub trait VirtualDisplayBackend: Send + Sync {
    fn driver_status(&self) -> VddDriverStatus;
    fn active_display(&self) -> Option<VirtualDisplayHandle>;

    fn is_hardware_mirror_active(&self) -> bool {
        false
    }

    fn mirrored_physical_display_id(&self) -> Option<u32> {
        None
    }

    fn create_display(
        &self,
        device_id: &str,
        name: &str,
        preset: VirtualDisplayPreset,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError>;

    async fn start_hardware_mirror_16x9(
        &self,
        physical_display_id: u32,
        device_id: &str,
        name: &str,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError>;

    fn update_preset(&self, preset: VirtualDisplayPreset) -> Result<(), VirtualDisplayError>;
    fn destroy_display(&self);

    async fn stop_and_destroy_display(&self) {
        self.destroy_display();
    }

    fn launch_driver_installer(&self) -> Result<(), VirtualDisplayError> {
        Err(VirtualDisplayError::InstallLaunchFailed(
            "当前环境未配置驱动安装程序".to_string(),
        ))
    }
}

#[async_trait]
pub trait ScreenCaptureBackend: Send + Sync {
    fn video_rate_readback(&self) -> Option<VideoRateReadback> { None }
    /// Permit the software encoder to lower the stream size under sustained load.
    fn set_fixed_fps(&self, _fps: u32) {}
    fn set_auto_reduce_resolution(&self, _enabled: bool) {}

    fn bind_send_queue(&self, _queue: std::sync::Weak<crate::send_queue::MediaSendQueue>) {}

    fn supports_hardware_hevc(&self, _width: u32, _height: u32, _fps: u32) -> bool {
        true
    }

    async fn start_capture(
        &self,
        target: CaptureTarget,
        config: VideoCaptureConfig,
        on_frame: VideoFrameCallback,
    ) -> Result<(), CaptureBackendError>;

    fn update_encoding_quality(&self, bitrate_kbps: u32, quality: f32);
    fn request_key_frame(&self);
    async fn stop_capture(&self);
}

#[async_trait]
pub trait AudioCaptureBackend: Send + Sync {
    fn is_primary_tap_active(&self) -> bool {
        true
    }

    async fn start_capture(
        &self,
        scope: AudioCaptureScope,
        mute_local_output: bool,
        on_packet: AudioPacketCallback,
    ) -> Result<(), AudioBackendError>;

    fn update_mute_local_output(&self, muted: bool) -> Result<(), AudioBackendError>;
    fn stop_capture(&self);
}

pub trait DisplayEnumeratorBackend: Send + Sync {
    fn active_displays(&self) -> Vec<PhysicalDisplayInfo>;
}

#[async_trait]
pub trait WindowEnumeratorBackend: Send + Sync {
    async fn active_windows(&self) -> Vec<ShareableWindowInfo>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SystemPowerEvent {
    WillSleep,
    ScreenLocked,
}

pub type PowerEventCallback = Arc<dyn Fn(SystemPowerEvent) + Send + Sync>;

pub trait SystemPowerMonitor: Send + Sync {
    fn start(&self, on_event: PowerEventCallback) -> Result<(), String>;
    fn stop(&self);
}

// --- Cast Transport Abstractions ---

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CastHandshakeRequest {
    pub client_id: String,
    pub client_name: String,
    pub supported_codecs: Vec<VideoCodec>,
    pub desired_mode: CastMode,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub audio_enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionWelcome {
    pub session_id: String,
    pub session_token: String,
    pub selected_codec: VideoCodec,
    pub udp_media_port: u16,
    pub initial_bitrate_kbps: u32,
    pub grace_period_seconds: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionResumeOk {
    pub udp_media_port: u16,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HandshakeOutcome {
    Welcome(SessionWelcome),
    PinChallenge { nonce: String },
    Rejected { code: String, current_caster: Option<String> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisconnectReason {
    UserDisconnect,
    HostSleep,
    GraceExpired,
    WindowClosed,
}

impl DisconnectReason {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::UserDisconnect => "user_disconnect",
            Self::HostSleep => "host_sleep",
            Self::GraceExpired => "grace_expired",
            Self::WindowClosed => "window_closed",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum TransportEvent {
    ForceKeyFrameRequested,
    BitrateHint { target_kbps: u32 },
    RttUpdated { rtt_ms: f64 },
    TransportModeChanged(String),
    Preempted { by_client_name: String },
    TerminatedByHost { reason: String },
    ConnectionDropped,
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum TransportError {
    #[error("连接失败：{0}")]
    ConnectionFailed(String),
    #[error("网络连接中断")]
    ConnectionLost,
    #[error("投屏 PIN 码错误，请重试")]
    InvalidPin,
    #[error("电视正在由 {} 投屏且已开启先到先得锁定", .current_caster.as_deref().unwrap_or("其他设备"))]
    BusyLocked { current_caster: Option<String> },
    #[error("电视（{device_id}）的 TLS 证书指纹已变更（{}…），为防止中间人攻击已阻止连接，请核对设备身份后重新信任。", &actual_fingerprint[..actual_fingerprint.len().min(12)])]
    UntrustedDeviceIdentity {
        device_id: String,
        expected_fingerprint: String,
        actual_fingerprint: String,
    },
    #[error("原显示器已断开，请重新选择（显示器 ID {0} 不可用）。")]
    TargetDisplayUnavailable(u32),
    #[error("协议错误：{0}")]
    ProtocolError(String),
}

pub type TransportEventCallback = Arc<dyn Fn(TransportEvent) + Send + Sync>;

#[async_trait]
pub trait CastTransport: Send + Sync {
    async fn select_display(&self, _session_id: &str, _id: &str) -> Result<(), TransportError> {
        Err(TransportError::ConnectionLost)
    }
    async fn display_state(
        &self,
        _session_id: &str,
    ) -> Option<quickscreen_core::session::DisplayState> {
        None
    }
    async fn connect(
        &self,
        device: &DiscoveredDevice,
        request: &CastHandshakeRequest,
        event_handler: TransportEventCallback,
    ) -> Result<HandshakeOutcome, TransportError>;

    async fn submit_pin(&self, pin: &str) -> Result<SessionWelcome, TransportError>;

    async fn resume_session(
        &self,
        device: &DiscoveredDevice,
        session_id: &str,
        session_token: &str,
    ) -> Result<SessionResumeOk, TransportError>;

    async fn send_switch_mode(
        &self,
        mode: CastMode,
        width: u32,
        height: u32,
        fps: u32,
    ) -> Result<(), TransportError>;

    async fn send_set_audio(&self, enabled: bool) -> Result<(), TransportError>;
    async fn set_audio_quality(&self, session_id: &str, hz: u32);
    async fn send_video_profile(&self, _session_id: &str, _profile: DirectVideoProfile) {}
    async fn send_video_frame(&self, frame: &EncodedVideoFrame);
    async fn send_audio_packet(&self, packet: &EncodedAudioPacket);
    async fn disconnect(&self, reason: DisconnectReason);
}
