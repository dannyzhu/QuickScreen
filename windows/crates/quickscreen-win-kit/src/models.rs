use std::collections::HashMap;
use std::net::Ipv4Addr;

use quickscreen_core::quick_code::{decode_quick_code, encode_quick_code, QuickCodeError};
use serde::{Deserialize, Serialize, Serializer};
use thiserror::Error;

pub struct QuickScreenDefaults;

impl QuickScreenDefaults {
    pub const CONTROL_PORT: u16 = quickscreen_core::DEFAULT_CONTROL_PORT;
    pub const MEDIA_UDP_PORT: u16 = quickscreen_core::DEFAULT_MEDIA_UDP_PORT;
    pub const BOOTSTRAP_HTTP_PORT: u16 = 9980;
    pub const MDNS_SERVICE_TYPE: &'static str = "_quickscreen._tcp.local.";
    pub const RECONNECT_GRACE_SECONDS: u32 = 15;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VideoCodec {
    H265,
    H264,
}

impl VideoCodec {
    pub const ALL: [VideoCodec; 2] = [VideoCodec::H265, VideoCodec::H264];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::H265 => "h265",
            Self::H264 => "h264",
        }
    }

    pub fn from_wire(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "h265" | "hevc" => Some(Self::H265),
            "h264" | "avc" => Some(Self::H264),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PreemptionPolicy {
    #[serde(rename = "last", alias = "last_wins")]
    LastWins,
    #[serde(rename = "lock", alias = "first_locked")]
    FirstLocked,
}

impl Default for PreemptionPolicy {
    fn default() -> Self {
        Self::LastWins
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CastMode {
    Mirror,
    Extend,
    AppWindow,
}

impl CastMode {
    pub const ALL: [CastMode; 3] = [CastMode::Mirror, CastMode::Extend, CastMode::AppWindow];

    pub fn display_title(self) -> &'static str {
        match self {
            Self::Mirror => "镜像屏幕",
            Self::Extend => "作为扩展副屏",
            Self::AppWindow => "共享应用窗口",
        }
    }
}

impl From<CastMode> for quickscreen_core::session::CastMode {
    fn from(mode: CastMode) -> Self {
        match mode {
            CastMode::Mirror => quickscreen_core::session::CastMode::Mirror,
            CastMode::Extend => quickscreen_core::session::CastMode::Extend,
            CastMode::AppWindow => quickscreen_core::session::CastMode::AppWindow,
        }
    }
}

/// Strictly 2 options — never stretch!
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MirrorAspectMode {
    KeepNative,
    Fit16x9,
}

impl Default for MirrorAspectMode {
    fn default() -> Self {
        Self::KeepNative
    }
}

impl MirrorAspectMode {
    pub const ALL: [MirrorAspectMode; 2] = [MirrorAspectMode::KeepNative, MirrorAspectMode::Fit16x9];

    pub fn display_title(self) -> &'static str {
        match self {
            Self::KeepNative => "保持原屏比例",
            Self::Fit16x9 => "适配电视 16:9",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceResolutionSpec {
    pub width: u32,
    pub height: u32,
    pub refresh_rate_hz: u32,
}

impl DeviceResolutionSpec {
    pub fn new(width: u32, height: u32, refresh_rate_hz: u32) -> Self {
        let (w, h) = if width == 0 || height == 0 {
            (1920, 1080)
        } else {
            (width.max(height), width.min(height))
        };
        let hz = if refresh_rate_hz > 0 {
            refresh_rate_hz
        } else {
            60
        };
        Self {
            width: w,
            height: h,
            refresh_rate_hz: hz,
        }
    }

    pub fn parse_strict(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let at_parts: Vec<&str> = trimmed.split('@').collect();
        if at_parts.len() != 1 && at_parts.len() != 2 {
            return None;
        }
        let dims_raw = at_parts[0]
            .trim()
            .replace('×', "x")
            .to_ascii_lowercase();
        let dim_parts: Vec<&str> = dims_raw.split('x').collect();
        if dim_parts.len() != 2 {
            return None;
        }
        let parsed_w = dim_parts[0].trim().parse::<u32>().ok()?;
        let parsed_h = dim_parts[1].trim().parse::<u32>().ok()?;
        if parsed_w == 0 || parsed_h == 0 {
            return None;
        }

        let mut fps = 60u32;
        if at_parts.len() == 2 {
            let mut fps_text = at_parts[1].trim().to_ascii_lowercase();
            if let Some(stripped) = fps_text.strip_suffix("hz") {
                fps_text = stripped.trim().to_string();
            } else if let Some(stripped) = fps_text.strip_suffix("fps") {
                fps_text = stripped.trim().to_string();
            }
            if let Ok(parsed_fps) = fps_text.parse::<u32>() {
                if parsed_fps > 0 {
                    fps = parsed_fps;
                }
            }
        }

        Some(Self::new(parsed_w, parsed_h, fps))
    }

    pub fn parse(raw: &str) -> Self {
        Self::parse_strict(raw).unwrap_or_else(|| Self::new(1920, 1080, 60))
    }

    pub fn tier_badge(&self) -> String {
        if self.width >= 7680 && self.height >= 4320 {
            "8K".to_string()
        } else if self.width >= 6016 && self.height >= 3384 {
            "6K".to_string()
        } else if self.width >= 5120 && self.height >= 2880 {
            "5K".to_string()
        } else if self.width >= 3840 && self.height >= 2160 {
            "4K".to_string()
        } else if self.width >= 2560 && self.height >= 1440 {
            "2K".to_string()
        } else if self.width >= 1920 && self.height >= 1080 {
            "1080p".to_string()
        } else if self.width >= 1280 && self.height >= 720 {
            "720p".to_string()
        } else {
            format!("{}p", self.height)
        }
    }

    pub fn dimensions_text(&self) -> String {
        format!("{}×{}", self.width, self.height)
    }

    pub fn compact_label(&self) -> String {
        format!("{} · {}", self.tier_badge(), self.dimensions_text())
    }

    pub fn supports_4k(&self) -> bool {
        self.width >= 3840 && self.height >= 2160
    }
}

impl Serialize for DeviceResolutionSpec {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct SpecDto {
            width: u32,
            height: u32,
            refresh_rate_hz: u32,
            tier_badge: String,
            dimensions_text: String,
            compact_label: String,
            supports_4k: bool,
        }
        let dto = SpecDto {
            width: self.width,
            height: self.height,
            refresh_rate_hz: self.refresh_rate_hz,
            tier_badge: self.tier_badge(),
            dimensions_text: self.dimensions_text(),
            compact_label: self.compact_label(),
            supports_4k: self.supports_4k(),
        };
        dto.serialize(serializer)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum MirrorResolutionPreset {
    #[serde(rename = "native")]
    Native,
    #[serde(rename = "1080p")]
    Hd1080p,
    #[serde(rename = "4k")]
    Uhd4k,
}

impl Default for MirrorResolutionPreset {
    fn default() -> Self {
        Self::Hd1080p
    }
}

impl MirrorResolutionPreset {
    pub const ALL: [MirrorResolutionPreset; 2] = [
        MirrorResolutionPreset::Hd1080p,
        MirrorResolutionPreset::Uhd4k,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Self::Hd1080p => "1080p",
            Self::Native => "native",
            Self::Uhd4k => "4k",
        }
    }

    pub fn display_title(self) -> &'static str {
        match self {
            Self::Hd1080p => "1080p 流畅",
            Self::Native => "原生匹配",
            Self::Uhd4k => "4K 超清",
        }
    }

    pub fn max_width(self) -> u32 {
        match self {
            Self::Hd1080p => 1920,
            Self::Native => 8192,
            Self::Uhd4k => 3840,
        }
    }

    pub fn max_height(self) -> u32 {
        match self {
            Self::Hd1080p => 1080,
            Self::Native => 4320,
            Self::Uhd4k => 2160,
        }
    }

    pub fn is_supported(self, spec: DeviceResolutionSpec) -> bool {
        self.max_width() <= spec.width && self.max_height() <= spec.height
    }

    pub fn supported_presets(device: Option<&DiscoveredDevice>) -> Vec<Self> {
        let Some(dev) = device else {
            return Self::ALL.to_vec();
        };
        let spec = dev.resolution_spec();
        let mut supported: Vec<Self> = Self::ALL
            .into_iter()
            .filter(|p| p.is_supported(spec))
            .collect();
        if dev.matched_display(Default::default(), None).is_some() {
            supported.push(Self::Native);
        }
        if supported.is_empty() {
            vec![Self::Hd1080p]
        } else {
            supported
        }
    }

    pub fn clamped(self, device: Option<&DiscoveredDevice>) -> Self {
        // Before connecting there is no active session to clamp against.
        if self == Self::Native && device.is_none() {
            return self;
        }
        let supported = Self::supported_presets(device);
        if supported.contains(&self) {
            self
        } else {
            supported.first().copied().unwrap_or(Self::Hd1080p)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum VirtualDisplayPreset {
    #[serde(rename = "1080p60")]
    Hd1080p60,
    #[serde(rename = "4k_hidpi")]
    Uhd4kHidpi,
    #[serde(rename = "4k_2k_hidpi")]
    Uhd4k2kHidpi,
    #[serde(rename = "4k60")]
    Uhd4k60,
    /// Resolved at connection time only. Never deserialize a driver mode from preferences.
    #[serde(skip)]
    Matched {
        width: u32,
        height: u32,
        hz: u32,
        scale: u32,
    },
}

impl Default for VirtualDisplayPreset {
    fn default() -> Self {
        Self::Hd1080p60
    }
}

impl VirtualDisplayPreset {
    pub const ALL: [VirtualDisplayPreset; 4] = [
        VirtualDisplayPreset::Hd1080p60,
        VirtualDisplayPreset::Uhd4kHidpi,
        VirtualDisplayPreset::Uhd4k2kHidpi,
        VirtualDisplayPreset::Uhd4k60,
    ];

    pub fn id(self) -> &'static str {
        match self {
            Self::Matched { .. } => "matched",
            Self::Hd1080p60 => "1080p60",
            Self::Uhd4kHidpi => "4k_hidpi",
            Self::Uhd4k2kHidpi => "4k_2k_hidpi",
            Self::Uhd4k60 => "4k60",
        }
    }

    pub fn display_title(self) -> &'static str {
        match self {
            Self::Matched { .. } => "自动匹配",
            Self::Hd1080p60 => "1080p @ 60fps（极速低延迟）",
            Self::Uhd4kHidpi => "4K HiDPI · 1080p 视野（推荐 4K 电视 · Retina 超清）",
            Self::Uhd4k2kHidpi => "4K HiDPI · 2K 视野（大桌面 · Retina 清晰）",
            Self::Uhd4k60 => "4K 原生 1:1（3840×2160 · 界面较小）",
        }
    }

    pub fn pixel_width(self) -> u32 {
        match self {
            Self::Matched { width, .. } => width,
            Self::Hd1080p60 => 1920,
            Self::Uhd4kHidpi | Self::Uhd4k2kHidpi | Self::Uhd4k60 => 3840,
        }
    }

    pub fn pixel_height(self) -> u32 {
        match self {
            Self::Matched { height, .. } => height,
            Self::Hd1080p60 => 1080,
            Self::Uhd4kHidpi | Self::Uhd4k2kHidpi | Self::Uhd4k60 => 2160,
        }
    }

    pub fn logical_width(self) -> u32 {
        match self {
            Self::Matched { width, scale, .. } => width * 100 / scale.max(1),
            Self::Hd1080p60 | Self::Uhd4kHidpi => 1920,
            Self::Uhd4k2kHidpi => 2560,
            Self::Uhd4k60 => 3840,
        }
    }

    pub fn logical_height(self) -> u32 {
        match self {
            Self::Matched { height, scale, .. } => height * 100 / scale.max(1),
            Self::Hd1080p60 | Self::Uhd4kHidpi => 1080,
            Self::Uhd4k2kHidpi => 1440,
            Self::Uhd4k60 => 2160,
        }
    }

    pub fn backing_pixel_width(self) -> u32 {
        match self {
            Self::Matched { width, .. } => width,
            Self::Hd1080p60 => 1920,
            Self::Uhd4kHidpi | Self::Uhd4k60 => 3840,
            Self::Uhd4k2kHidpi => 5120,
        }
    }

    pub fn backing_pixel_height(self) -> u32 {
        match self {
            Self::Matched { height, .. } => height,
            Self::Hd1080p60 => 1080,
            Self::Uhd4kHidpi | Self::Uhd4k60 => 2160,
            Self::Uhd4k2kHidpi => 2880,
        }
    }

    pub fn is_hidpi(self) -> bool {
        matches!(self, Self::Uhd4kHidpi | Self::Uhd4k2kHidpi)
    }

    pub fn refresh_rate_hz(self) -> u32 {
        if let Self::Matched { hz, .. } = self {
            hz
        } else {
            60
        }
    }

    pub fn is_supported(self, spec: DeviceResolutionSpec) -> bool {
        self.pixel_width() <= spec.width && self.pixel_height() <= spec.height
    }

    pub fn supported_presets(device: Option<&DiscoveredDevice>) -> Vec<Self> {
        let Some(dev) = device else {
            return Self::ALL.to_vec();
        };
        let spec = dev.resolution_spec();
        let supported: Vec<Self> = Self::ALL
            .into_iter()
            .filter(|p| p.is_supported(spec))
            .collect();
        if supported.is_empty() {
            vec![Self::Hd1080p60]
        } else {
            supported
        }
    }

    pub fn clamped(self, device: Option<&DiscoveredDevice>) -> Self {
        let supported = Self::supported_presets(device);
        if supported.contains(&self) {
            self
        } else {
            supported.first().copied().unwrap_or(Self::Hd1080p60)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StreamQualityTier {
    Smooth,
    High,
    Ultra,
}

impl Default for StreamQualityTier {
    fn default() -> Self {
        Self::High
    }
}

impl StreamQualityTier {
    pub const ALL: [StreamQualityTier; 3] = [
        StreamQualityTier::Smooth,
        StreamQualityTier::High,
        StreamQualityTier::Ultra,
    ];

    pub fn display_title(self) -> &'static str {
        match self {
            Self::Smooth => "流畅",
            Self::High => "高清",
            Self::Ultra => "超清原画",
        }
    }

    pub fn detail_description(self, max_w: u32, max_h: u32) -> &'static str {
        let w = max_w.max(max_h);
        let h = max_w.min(max_h);
        match self {
            Self::Smooth => "省流低延迟（适合信号一般的多人无线网络）",
            Self::High => {
                if w >= 3840 && h >= 2160 {
                    "均衡高画质（4K 约 36 Mbps，兼顾清晰度与流畅度）"
                } else if w >= 2560 && h >= 1440 {
                    "均衡高画质（2K 约 24 Mbps，兼顾清晰度与流畅度）"
                } else {
                    "均衡高画质（1080p 约 16 Mbps，兼顾清晰度与流畅度）"
                }
            }
            Self::Ultra => {
                if w >= 3840 && h >= 2160 {
                    "原画高码率（4K 约 52 Mbps，代码与细小文字极锐利）"
                } else if w >= 2560 && h >= 1440 {
                    "原画高码率（2K 约 35 Mbps，代码与细小文字极锐利）"
                } else {
                    "原画高码率（1080p 约 23 Mbps，代码与细小文字极锐利）"
                }
            }
        }
    }

    pub fn bitrate_multiplier(self) -> f64 {
        match self {
            Self::Smooth => 0.60,
            Self::High => 1.00,
            Self::Ultra => 1.45,
        }
    }

    pub fn encoder_quality(self) -> f32 {
        match self {
            Self::Smooth => 0.68,
            Self::High => 0.82,
            Self::Ultra => 0.92,
        }
    }

    pub fn recommended_bitrate_kbps(
        width: u32,
        height: u32,
        codec: VideoCodec,
        quality_tier: StreamQualityTier,
    ) -> u32 {
        let pixels = (width as u64).saturating_mul(height as u64);
        let base: u32 = if pixels >= 3840 * 2000 {
            if codec == VideoCodec::H265 {
                36_000
            } else {
                42_000
            }
        } else if pixels >= 2560 * 1400 {
            if codec == VideoCodec::H265 {
                24_000
            } else {
                28_000
            }
        } else if codec == VideoCodec::H265 {
            16_000
        } else {
            20_000
        };
        let scaled = ((base as f64) * quality_tier.bitrate_multiplier()).round() as u32;
        scaled.max(2_000)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EndpointSource {
    QuickCode,
    DirectAddress,
    Bonjour,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedEndpoint {
    pub host: String,
    pub port: u16,
    pub source: EndpointSource,
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum QuickConnectError {
    #[error("请输入 6 位快连码或 IP 地址。")]
    EmptyInput,
    #[error("快连码必须为 6 位字符。")]
    InvalidCodeLength,
    #[error("快连码包含无效字符 '{0}'。")]
    InvalidCharacter(char),
    #[error("快连码校验失败，请检查是否输入有误。")]
    ChecksumMismatch,
    #[error("仅支持私有局域网 IPv4 地址（192.168.x.x、10.x.x.x、172.16-31.x.x）。")]
    UnsupportedSubnet,
    #[error("端口超出当前网段快连码可编码范围。")]
    PortOutOfRange,
    #[error("无效的 IPv4 地址或端口。")]
    InvalidAddress,
}

impl From<QuickCodeError> for QuickConnectError {
    fn from(err: QuickCodeError) -> Self {
        match err {
            QuickCodeError::UnsupportedSubnet(_) => Self::UnsupportedSubnet,
            QuickCodeError::UnsupportedPort(_) => Self::PortOutOfRange,
            QuickCodeError::InvalidLength => Self::InvalidCodeLength,
            QuickCodeError::InvalidCharacter(c) => Self::InvalidCharacter(c),
            QuickCodeError::ChecksumMismatch => Self::ChecksumMismatch,
            QuickCodeError::ReservedSubnetType => Self::UnsupportedSubnet,
            QuickCodeError::InvalidTarget(_) => Self::InvalidAddress,
        }
    }
}

pub struct QuickConnectResolver;

impl QuickConnectResolver {
    pub fn parse_ipv4(host: &str) -> Option<Ipv4Addr> {
        let trimmed = host.trim();
        let parts: Vec<&str> = trimmed.split('.').collect();
        if parts.len() != 4 {
            return None;
        }
        let mut octets = [0u8; 4];
        for (i, part) in parts.iter().enumerate() {
            if part.is_empty()
                || !part.bytes().all(|b| b.is_ascii_digit())
                || (part.len() > 1 && part.starts_with('0'))
            {
                return None;
            }
            octets[i] = part.parse::<u8>().ok()?;
        }
        Some(Ipv4Addr::from(octets))
    }

    pub fn encode(host: &str, port: u16) -> Result<String, QuickConnectError> {
        let ip = Self::parse_ipv4(host).ok_or(QuickConnectError::InvalidAddress)?;
        encode_quick_code(ip, port).map_err(Into::into)
    }

    pub fn decode_code(raw: &str) -> Result<ResolvedEndpoint, QuickConnectError> {
        let cleaned: String = raw
            .trim()
            .chars()
            .filter(|c| *c != '-' && !c.is_whitespace())
            .collect();
        if cleaned.is_empty() {
            return Err(QuickConnectError::EmptyInput);
        }
        let sock = decode_quick_code(&cleaned)?;
        Ok(ResolvedEndpoint {
            host: sock.ip().to_string(),
            port: sock.port(),
            source: EndpointSource::QuickCode,
        })
    }

    pub fn resolve(raw_input: &str) -> Result<ResolvedEndpoint, QuickConnectError> {
        let trimmed = raw_input.trim();
        if trimmed.is_empty() {
            return Err(QuickConnectError::EmptyInput);
        }
        if trimmed.contains('.') || trimmed.contains(':') {
            let parts: Vec<&str> = trimmed.split(':').collect();
            match parts.as_slice() {
                [host_str] => {
                    Self::parse_ipv4(host_str).ok_or(QuickConnectError::InvalidAddress)?;
                    Ok(ResolvedEndpoint {
                        host: (*host_str).to_string(),
                        port: QuickScreenDefaults::CONTROL_PORT,
                        source: EndpointSource::DirectAddress,
                    })
                }
                [host_str, port_str] => {
                    Self::parse_ipv4(host_str).ok_or(QuickConnectError::InvalidAddress)?;
                    let port = port_str
                        .parse::<u16>()
                        .map_err(|_| QuickConnectError::InvalidAddress)?;
                    if port == 0 {
                        return Err(QuickConnectError::InvalidAddress);
                    }
                    Ok(ResolvedEndpoint {
                        host: (*host_str).to_string(),
                        port,
                        source: EndpointSource::DirectAddress,
                    })
                }
                _ => Err(QuickConnectError::InvalidAddress),
            }
        } else {
            Self::decode_code(trimmed)
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DiscoveryParseError {
    #[error("missing host")]
    MissingHost,
    #[error("invalid port")]
    InvalidPort,
}

fn default_supported_codecs() -> Vec<VideoCodec> {
    vec![VideoCodec::H265, VideoCodec::H264]
}

fn default_max_resolution() -> String {
    "1920x1080@60".to_string()
}

fn default_app_version() -> String {
    "1.0.0".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredDevice {
    pub id: String,
    pub room_name: String,
    #[serde(default)]
    pub organization_name: String,
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub web_port: Option<u16>,
    #[serde(default = "default_supported_codecs")]
    pub supported_codecs: Vec<VideoCodec>,
    #[serde(default = "default_max_resolution")]
    pub max_resolution: String,
    #[serde(default)]
    pub display_px: Option<String>,
    #[serde(default, alias = "codec_caps")]
    pub codec_caps: String,
    #[serde(default)]
    pub requires_pin: bool,
    #[serde(default)]
    pub is_busy: bool,
    #[serde(default)]
    pub preemption_policy: PreemptionPolicy,
    #[serde(default = "default_app_version")]
    pub app_version: String,
    #[serde(default)]
    pub estimated_latency_ms: Option<u32>,
}

impl DiscoveredDevice {
    pub fn new(id: impl Into<String>, room_name: impl Into<String>, host: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            room_name: room_name.into(),
            organization_name: String::new(),
            host: host.into(),
            web_port: None,
            port: QuickScreenDefaults::CONTROL_PORT,
            supported_codecs: vec![VideoCodec::H265, VideoCodec::H264],
            max_resolution: "3840x2160@60".to_string(),
            display_px: None,
            codec_caps: String::new(),
            requires_pin: false,
            is_busy: false,
            preemption_policy: PreemptionPolicy::LastWins,
            app_version: "1.0.0".to_string(),
            estimated_latency_ms: None,
        }
    }

    pub fn parsed_codec_capabilities(&self) -> HashMap<VideoCodec, DeviceResolutionSpec> {
        let trimmed = self.codec_caps.trim();
        if trimmed.is_empty() {
            return HashMap::new();
        }
        let mut result = HashMap::new();
        for entry in trimmed.split(',') {
            let Some((codec_key, spec_raw)) = entry.split_once(':') else {
                continue;
            };
            let Some(codec) = VideoCodec::from_wire(codec_key) else {
                continue;
            };
            let Some(spec) = DeviceResolutionSpec::parse_strict(spec_raw) else {
                continue;
            };
            result.insert(codec, spec);
        }
        result
    }

    pub fn effective_supported_codecs(&self) -> Vec<VideoCodec> {
        let mut declared = Vec::new();
        for &codec in &self.supported_codecs {
            if !declared.contains(&codec) {
                declared.push(codec);
            }
        }
        let caps = self.parsed_codec_capabilities();
        if !caps.is_empty() {
            let intersected: Vec<VideoCodec> = declared
                .iter()
                .copied()
                .filter(|c| caps.contains_key(c))
                .collect();
            if !intersected.is_empty() {
                return intersected;
            }
            let from_caps: Vec<VideoCodec> = [VideoCodec::H265, VideoCodec::H264]
                .into_iter()
                .filter(|c| caps.contains_key(c))
                .collect();
            if !from_caps.is_empty() {
                return from_caps;
            }
        }
        if declared.is_empty() {
            vec![VideoCodec::H264]
        } else {
            declared
        }
    }

    pub fn resolution_spec_if_supported(&self, codec: VideoCodec) -> Option<DeviceResolutionSpec> {
        let supported = self.effective_supported_codecs();
        if !supported.contains(&codec) {
            return None;
        }
        let caps = self.parsed_codec_capabilities();
        if !caps.is_empty() {
            caps.get(&codec).copied()
        } else {
            Some(DeviceResolutionSpec::parse(&self.max_resolution))
        }
    }

    pub fn resolution_spec_for_codec(&self, codec: VideoCodec) -> DeviceResolutionSpec {
        if let Some(cap) = self.resolution_spec_if_supported(codec) {
            return cap;
        }
        if let Some(cap) = self.parsed_codec_capabilities().get(&codec).copied() {
            return cap;
        }
        DeviceResolutionSpec::parse(&self.max_resolution)
    }

    pub fn preferred_codecs(&self, width: u32, height: u32) -> Vec<VideoCodec> {
        self.sender_codecs(width, height, true)
    }

    pub fn sender_codecs(&self, width: u32, height: u32, hardware_hevc: bool) -> Vec<VideoCodec> {
        let req_w = width.max(height);
        let req_h = width.min(height);
        let supported = self.effective_supported_codecs();
        let order = if hardware_hevc {
            VideoCodec::ALL
        } else {
            [VideoCodec::H264, VideoCodec::H265]
        };
        let canonical: Vec<VideoCodec> = order
            .into_iter()
            .filter(|c| supported.contains(c))
            .collect();
        let candidates = if canonical.is_empty() {
            supported
        } else {
            canonical
        };
        let mut supporting = Vec::new();
        let mut others = Vec::new();
        for codec in candidates {
            let ok = self
                .resolution_spec_if_supported(codec)
                .map(|spec| spec.width >= req_w && spec.height >= req_h)
                .unwrap_or(false);
            if ok {
                supporting.push(codec);
            } else {
                others.push(codec);
            }
        }
        supporting.extend(others);
        supporting
    }

    pub fn resolution_spec(&self) -> DeviceResolutionSpec {
        let supported = self.effective_supported_codecs();
        let caps = self.parsed_codec_capabilities();
        let best = supported
            .into_iter()
            .filter_map(|c| caps.get(&c).copied())
            .max_by(|lhs, rhs| {
                let lhs_area = (lhs.width as u64) * (lhs.height as u64);
                let rhs_area = (rhs.width as u64) * (rhs.height as u64);
                lhs_area
                    .cmp(&rhs_area)
                    .then_with(|| lhs.refresh_rate_hz.cmp(&rhs.refresh_rate_hz))
                    .then_with(|| lhs.width.cmp(&rhs.width))
            });
        best.unwrap_or_else(|| DeviceResolutionSpec::parse(&self.max_resolution))
    }

    pub fn quick_connect_code(&self) -> Option<String> {
        QuickConnectResolver::encode(&self.host, self.port).ok()
    }

    pub fn from_mdns(
        instance_name: &str,
        host: &str,
        port: u16,
        txt: &HashMap<String, String>,
    ) -> Result<Self, DiscoveryParseError> {
        let trimmed_host = host.trim();
        if trimmed_host.is_empty() {
            return Err(DiscoveryParseError::MissingHost);
        }
        if port == 0 {
            return Err(DiscoveryParseError::InvalidPort);
        }

        let device_id = txt
            .get("id")
            .filter(|s| !s.trim().is_empty())
            .cloned()
            .unwrap_or_else(|| format!("bonjour-{trimmed_host}:{port}"));
        let room_name = txt
            .get("room")
            .filter(|s| !s.trim().is_empty())
            .cloned()
            .unwrap_or_else(|| instance_name.to_string());
        let org = txt.get("org").cloned().unwrap_or_default();
        let codecs_raw = txt.get("codecs").map(String::as_str).unwrap_or("h265,h264");
        let parsed_codecs: Vec<VideoCodec> = codecs_raw
            .split(',')
            .filter_map(VideoCodec::from_wire)
            .collect();
        let supported_codecs = if parsed_codecs.is_empty() {
            vec![VideoCodec::H264]
        } else {
            parsed_codecs
        };
        let max_resolution = txt
            .get("max_res")
            .cloned()
            .unwrap_or_else(|| "1920x1080@60".to_string());
        let codec_caps = txt
            .get("codec_caps")
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let requires_pin = txt
            .get("pin")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let is_busy = txt
            .get("busy")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let preemption_policy = match txt.get("preempt").map(String::as_str) {
            Some("lock") | Some("first_locked") => PreemptionPolicy::FirstLocked,
            _ => PreemptionPolicy::LastWins,
        };
        let app_version = txt
            .get("ver")
            .cloned()
            .unwrap_or_else(|| "1.0.0".to_string());

        Ok(Self {
            id: device_id,
            room_name,
            organization_name: org,
            host: trimmed_host.to_string(),
            port,
            web_port: txt.get("web_port").and_then(|v| v.parse().ok()),
            supported_codecs,
            max_resolution,
            display_px: txt.get("display_px").cloned(),
            codec_caps,
            requires_pin,
            is_busy,
            preemption_policy,
            app_version,
            estimated_latency_ms: None,
        })
    }

    pub fn manual(endpoint: &ResolvedEndpoint, label: Option<&str>, max_resolution: Option<&str>) -> Self {
        Self {
            id: format!("manual-{}-{}", endpoint.host, endpoint.port),
            room_name: label.unwrap_or(&endpoint.host).to_string(),
            organization_name: if endpoint.source == EndpointSource::QuickCode {
                "快连码直连".to_string()
            } else {
                "IP 直连".to_string()
            },
            host: endpoint.host.clone(),
            port: endpoint.port,
            web_port: None,
            supported_codecs: vec![VideoCodec::H265, VideoCodec::H264],
            max_resolution: max_resolution.unwrap_or("1920x1080@60").to_string(),
            display_px: None,
            codec_caps: String::new(),
            requires_pin: false,
            is_busy: false,
            preemption_policy: PreemptionPolicy::LastWins,
            app_version: "1.0.0".to_string(),
            estimated_latency_ms: None,
        }
    }
}

impl Serialize for DiscoveredDevice {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct DeviceDto<'a> {
            id: &'a str,
            room_name: &'a str,
            organization_name: &'a str,
            host: &'a str,
            port: u16,
            web_port: Option<u16>,
            supported_codecs: &'a [VideoCodec],
            max_resolution: &'a str,
            display_px: Option<&'a str>,
            codec_caps: &'a str,
            requires_pin: bool,
            is_busy: bool,
            preemption_policy: PreemptionPolicy,
            app_version: &'a str,
            estimated_latency_ms: Option<u32>,
            quick_connect_code: Option<String>,
            resolution_spec: DeviceResolutionSpec,
        }
        let dto = DeviceDto {
            id: &self.id,
            room_name: &self.room_name,
            organization_name: &self.organization_name,
            host: &self.host,
            port: self.port,
            web_port: self.web_port,
            supported_codecs: &self.supported_codecs,
            max_resolution: &self.max_resolution,
            display_px: self.display_px.as_deref(),
            codec_caps: &self.codec_caps,
            requires_pin: self.requires_pin,
            is_busy: self.is_busy,
            preemption_policy: self.preemption_policy,
            app_version: &self.app_version,
            estimated_latency_ms: self.estimated_latency_ms,
            quick_connect_code: self.quick_connect_code(),
            resolution_spec: self
                .matched_display(Default::default(), None)
                .map(|p| DeviceResolutionSpec::new(
                    p.pixel_width(),
                    p.pixel_height(),
                    p.refresh_rate_hz(),
                ))
                .unwrap_or_else(|| self.resolution_spec()),
        };
        dto.serialize(serializer)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FavoriteDeviceRecord {
    pub id: String,
    pub room_name: String,
    #[serde(default)]
    pub organization_name: String,
    pub host: String,
    pub port: u16,
    #[serde(default)]
    pub web_port: Option<u16>,
    #[serde(default = "default_max_resolution")]
    pub max_resolution: String,
    #[serde(default, alias = "codec_caps", alias = "codecCapabilities")]
    pub codec_caps: String,
    #[serde(default)]
    pub last_seen_at_ms: u64,
}

impl FavoriteDeviceRecord {
    pub fn from_device(device: &DiscoveredDevice, last_seen_at_ms: u64) -> Self {
        Self {
            id: device.id.clone(),
            room_name: device.room_name.clone(),
            organization_name: device.organization_name.clone(),
            host: device.host.clone(),
            port: device.port,
            web_port: device.web_port,
            max_resolution: device.max_resolution.clone(),
            codec_caps: device.codec_caps.clone(),
            last_seen_at_ms,
        }
    }

    pub fn to_discovered_device(&self) -> DiscoveredDevice {
        DiscoveredDevice {
            id: self.id.clone(),
            room_name: self.room_name.clone(),
            organization_name: self.organization_name.clone(),
            host: self.host.clone(),
            port: self.port,
            web_port: self.web_port,
            supported_codecs: vec![VideoCodec::H265, VideoCodec::H264],
            max_resolution: self.max_resolution.clone(),
            display_px: None,
            codec_caps: self.codec_caps.clone(),
            requires_pin: false,
            is_busy: false,
            preemption_policy: PreemptionPolicy::LastWins,
            app_version: "1.0.0".to_string(),
            estimated_latency_ms: None,
        }
    }

    pub fn resolution_spec(&self) -> DeviceResolutionSpec {
        self.to_discovered_device().resolution_spec()
    }
}

impl Serialize for FavoriteDeviceRecord {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct FavDto<'a> {
            id: &'a str,
            room_name: &'a str,
            organization_name: &'a str,
            host: &'a str,
            port: u16,
            web_port: Option<u16>,
            max_resolution: &'a str,
            codec_caps: &'a str,
            last_seen_at_ms: u64,
            resolution_spec: DeviceResolutionSpec,
        }
        let dto = FavDto {
            id: &self.id,
            room_name: &self.room_name,
            organization_name: &self.organization_name,
            host: &self.host,
            port: self.port,
            web_port: self.web_port,
            max_resolution: &self.max_resolution,
            codec_caps: &self.codec_caps,
            last_seen_at_ms: self.last_seen_at_ms,
            resolution_spec: self.resolution_spec(),
        };
        dto.serialize(serializer)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhysicalDisplayInfo {
    pub id: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub pixel_width: u32,
    pub pixel_height: u32,
    pub is_main: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareableWindowInfo {
    pub id: u64,
    pub title: String,
    pub app_name: String,
    pub exe_name: String,
    pub owning_pid: u32,
    pub width: u32,
    pub height: u32,
    pub is_on_screen: bool,
    pub thumbnail_data_url: Option<String>,
    pub app_icon_data_url: Option<String>,
}

impl ShareableWindowInfo {
    pub fn display_title(&self) -> &str {
        let trimmed = self.title.trim();
        if trimmed.is_empty() {
            &self.app_name
        } else {
            trimmed
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AudioCaptureScope {
    SystemGlobal,
    #[serde(rename_all = "camelCase")]
    ProcessTree {
        pid: u32,
        app_name: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AudioShareStatus {
    Off,
    #[serde(rename_all = "camelCase")]
    SystemAudioActive {
        local_muted: bool,
    },
    #[serde(rename_all = "camelCase")]
    AppAudioActive {
        app_name: String,
        local_muted: bool,
    },
    #[serde(rename_all = "camelCase")]
    WaitingForAppAudio {
        app_name: String,
    },
    #[serde(rename_all = "camelCase")]
    VideoOnlySilent {
        reason: String,
    },
}

impl Default for AudioShareStatus {
    fn default() -> Self {
        Self::Off
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum VddDriverStatus {
    Installed { version: String },
    /// VMware SVGA can expose a second desktop without installing IddCx.
    #[serde(rename = "vmware_tools")]
    VmwareTools,
    NotInstalled,
    Error { message: String },
}

impl VddDriverStatus {
    pub fn can_extend(&self) -> bool {
        matches!(self, Self::Installed { .. } | Self::VmwareTools)
    }
}

impl Default for VddDriverStatus {
    fn default() -> Self {
        Self::NotInstalled
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetrySnapshot {
    pub rtt_ms: Option<f64>,
    pub fps: f64,
    pub bitrate_kbps: u32,
    pub transport: String,
    pub dropped_video_frames: u64,
    pub dropped_audio_packets: u64,
}

impl Default for TelemetrySnapshot {
    fn default() -> Self {
        Self {
            rtt_ms: None,
            fps: 0.0,
            bitrate_kbps: 0,
            transport: "udp".to_string(),
            dropped_video_frames: 0,
            dropped_audio_packets: 0,
        }
    }
}

impl TelemetrySnapshot {
    pub fn formatted_rtt_text(&self) -> String {
        match self.rtt_ms {
            Some(rtt) => format!("{rtt:.1} ms"),
            None => "待测".to_string(),
        }
    }

    pub fn compact_rtt_text(&self) -> String {
        match self.rtt_ms {
            Some(rtt) => format!("{rtt:.0} ms"),
            None => "待测".to_string(),
        }
    }
}

impl Serialize for TelemetrySnapshot {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct TelemetryDto<'a> {
            rtt_ms: Option<f64>,
            fps: f64,
            bitrate_kbps: u32,
            transport: &'a str,
            dropped_video_frames: u64,
            dropped_audio_packets: u64,
            formatted_rtt_text: String,
            compact_rtt_text: String,
        }
        let dto = TelemetryDto {
            rtt_ms: self.rtt_ms,
            fps: self.fps,
            bitrate_kbps: self.bitrate_kbps,
            transport: &self.transport,
            dropped_video_frames: self.dropped_video_frames,
            dropped_audio_packets: self.dropped_audio_packets,
            formatted_rtt_text: self.formatted_rtt_text(),
            compact_rtt_text: self.compact_rtt_text(),
        };
        dto.serialize(serializer)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingCertVerification {
    pub id: String,
    pub device: DiscoveredDevice,
    pub expected_fingerprint: String,
    pub actual_fingerprint: String,
    pub expected_formatted: String,
    pub actual_formatted: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveCastSession {
    pub device: DiscoveredDevice,
    pub session_id: String,
    pub session_token: String,
    pub codec: VideoCodec,
    pub grace_period_seconds: u32,
    pub mode: CastMode,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub display_id: Option<u32>,
    pub window_id: Option<u64>,
    pub window_title: Option<String>,
    pub window_app_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CastSessionState {
    Idle,
    #[serde(rename_all = "camelCase")]
    Connecting {
        device: DiscoveredDevice,
    },
    #[serde(rename_all = "camelCase")]
    PinRequired {
        device: DiscoveredDevice,
        nonce: String,
    },
    #[serde(rename_all = "camelCase")]
    Streaming {
        session: ActiveCastSession,
    },
    #[serde(rename_all = "camelCase")]
    ReconnectingGrace {
        session: ActiveCastSession,
        remaining_seconds: u32,
    },
    #[serde(rename_all = "camelCase")]
    Preempted {
        by: String,
    },
}

impl Default for CastSessionState {
    fn default() -> Self {
        Self::Idle
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum QuickConnectResult {
    Diagnostic { device: DiscoveredDevice },
    Connected { device: DiscoveredDevice },
    NeedsWindowPicker { device: DiscoveredDevice },
    Cancelled,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UiAppStateSnapshot {
    #[serde(default)]
    pub display_match: Option<crate::DisplayMatch>,
    #[serde(default)]
    pub diagnostic_target: Option<DiscoveredDevice>,
    #[serde(default)]
    pub profile_status: String,
    #[serde(default)]
    pub profile_notice: String,
    #[serde(default)]
    pub target_fingerprint: String,
    pub devices: Vec<DiscoveredDevice>,
    pub offline_favorites: Vec<FavoriteDeviceRecord>,
    pub starred_device_ids: Vec<String>,
    pub is_scanning: bool,
    pub selected_device_id: Option<String>,
    pub resolved_target_device_id: Option<String>,
    pub is_selected_device_offline: bool,
    pub session_state: CastSessionState,
    pub selected_mode: CastMode,
    pub selected_preset: VirtualDisplayPreset,
    pub supported_extend_presets: Vec<VirtualDisplayPreset>,
    pub mirror_aspect_mode: MirrorAspectMode,
    pub mirror_resolution_preset: MirrorResolutionPreset,
    pub supported_mirror_presets: Vec<MirrorResolutionPreset>,
    pub window_resolution_preset: MirrorResolutionPreset,
    pub supported_window_presets: Vec<MirrorResolutionPreset>,
    pub quality_tier: StreamQualityTier,
    pub quality_detail_description: String,
    pub audio_to_tv_enabled: bool,
    pub audio_quality_hz: u32,
    pub dual_audio_enabled: bool,
    pub audio_share_status: AudioShareStatus,
    pub vdd_status: VddDriverStatus,
    pub physical_displays: Vec<PhysicalDisplayInfo>,
    pub selected_mirror_display_id: Option<u32>,
    pub is_selected_mirror_display_missing: bool,
    pub shareable_windows: Vec<ShareableWindowInfo>,
    pub selected_window_id: Option<u64>,
    pub telemetry: TelemetrySnapshot,
    pub is_submitting_pin: bool,
    pub pending_cert_verification: Option<PendingCertVerification>,
    pub last_error: Option<String>,
    pub tray_only_mode: bool,
    #[serde(default)]
    pub fixed_fps: u32,
    #[serde(default)]
    pub auto_reduce_resolution: bool,
    pub app_version: String,
}
