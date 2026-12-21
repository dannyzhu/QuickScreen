use std::net::SocketAddr;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::time::timeout;

use crate::models::{
    DeviceResolutionSpec, DiscoveredDevice, EndpointSource, FavoriteDeviceRecord,
    QuickScreenDefaults, ResolvedEndpoint, VideoCodec,
};

pub const DEFAULT_BOOTSTRAP_PROBE_TIMEOUT: Duration = Duration::from_millis(700);

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BootstrapProbeMetadata {
    #[serde(default)]
    pub diagnostics_only: bool,
    pub device_id: Option<String>,
    pub web_port: Option<u16>,
    pub room_name: Option<String>,
    pub max_res: Option<String>,
    pub display_px: Option<String>,
    pub codec_caps: Option<String>,
    pub supported_codecs: Option<Vec<String>>,
    pub max_wallpaper_width: Option<u32>,
    pub max_wallpaper_height: Option<u32>,
    pub cast_state: Option<String>,
    pub app_version: Option<String>,
}

impl BootstrapProbeMetadata {
    pub fn resolve_probed_device(&self, endpoint: &ResolvedEndpoint) -> DiscoveredDevice {
        let trimmed_id = self.device_id.as_deref().unwrap_or("").trim();
        let trimmed_room = self.room_name.as_deref().unwrap_or("").trim();
        let trimmed_max_res = self.max_res.as_deref().unwrap_or("").trim();
        let trimmed_codec_caps = self.codec_caps.as_deref().unwrap_or("").trim();

        let max_res = if !trimmed_max_res.is_empty() {
            let spec = DeviceResolutionSpec::parse(trimmed_max_res);
            format!("{}x{}@{}", spec.width, spec.height, spec.refresh_rate_hz)
        } else {
            // Never derive video decode capability from wallpaper dimensions.
            "1920x1080@60".to_string()
        };

        let mut parsed_codecs = Vec::new();
        if let Some(raw_codecs) = &self.supported_codecs {
            for raw in raw_codecs {
                if let Some(codec) = VideoCodec::from_wire(raw) {
                    if !parsed_codecs.contains(&codec) {
                        parsed_codecs.push(codec);
                    }
                }
            }
        }

        let mut device = DiscoveredDevice {
            id: if trimmed_id.is_empty() {
                format!("manual-{}-{}", endpoint.host, endpoint.port)
            } else {
                trimmed_id.to_string()
            },
            room_name: if trimmed_room.is_empty() {
                endpoint.host.clone()
            } else {
                trimmed_room.to_string()
            },
            organization_name: if endpoint.source == EndpointSource::QuickCode {
                "快连码直连".to_string()
            } else {
                "IP 直连".to_string()
            },
            host: endpoint.host.clone(),
            port: endpoint.port,
            web_port: self.web_port,
            supported_codecs: if parsed_codecs.is_empty() {
                vec![VideoCodec::H265, VideoCodec::H264]
            } else {
                parsed_codecs.clone()
            },
            max_resolution: max_res,
            display_px: self.display_px.clone(),
            codec_caps: trimmed_codec_caps.to_string(),
            requires_pin: false,
            is_busy: false,
            preemption_policy: Default::default(),
            app_version: self
                .app_version
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("1.0.0")
                .to_string(),
            estimated_latency_ms: None,
        };

        if parsed_codecs.is_empty() && !device.parsed_codec_capabilities().is_empty() {
            device.supported_codecs = device.effective_supported_codecs();
        }
        device
    }

    pub fn resolve_probed_favorite_device(
        &self,
        record: &FavoriteDeviceRecord,
    ) -> DiscoveredDevice {
        let endpoint = ResolvedEndpoint {
            host: record.host.clone(),
            port: record.port,
            source: EndpointSource::DirectAddress,
        };
        let base = self.resolve_probed_device(&endpoint);
        let trimmed_id = self.device_id.as_deref().unwrap_or("").trim();
        let trimmed_room = self.room_name.as_deref().unwrap_or("").trim();
        let trimmed_cast_state = self.cast_state.as_deref().unwrap_or("").trim();
        let trimmed_app_version = self.app_version.as_deref().unwrap_or("").trim();

        let resolved_id = if trimmed_id.is_empty() {
            record.id.clone()
        } else {
            trimmed_id.to_string()
        };
        let resolved_room = if !trimmed_room.is_empty() {
            trimmed_room.to_string()
        } else if !record.room_name.is_empty() {
            record.room_name.clone()
        } else {
            base.room_name
        };
        let is_busy = !trimmed_cast_state.is_empty()
            && !trimmed_cast_state.eq_ignore_ascii_case("IDLE");
        let app_version = if trimmed_app_version.is_empty() {
            "1.0.0".to_string()
        } else {
            trimmed_app_version.to_string()
        };

        DiscoveredDevice {
            id: resolved_id,
            room_name: resolved_room,
            organization_name: record.organization_name.clone(),
            host: base.host,
            port: base.port,
            web_port: base.web_port.or(record.web_port),
            supported_codecs: base.supported_codecs,
            max_resolution: base.max_resolution,
            display_px: base.display_px,
            codec_caps: base.codec_caps,
            requires_pin: false,
            is_busy,
            preemption_policy: Default::default(),
            app_version,
            estimated_latency_ms: None,
        }
    }
}

/// Performs a direct raw `TcpStream` HTTP/1.1 GET `/api/v1/bootstrap` probe
/// to `<host>:<bootstrap_port>` (default 9980) with a 700ms timeout.
/// Completely bypasses any OS/environment HTTP proxy!
pub async fn fetch_bootstrap_metadata(host: &str) -> Option<BootstrapProbeMetadata> {
    fetch_bootstrap_metadata_with_port(
        host,
        QuickScreenDefaults::BOOTSTRAP_HTTP_PORT,
        DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
    )
    .await
}

pub async fn fetch_bootstrap_metadata_with_port(
    host: &str,
    bootstrap_port: u16,
    probe_timeout: Duration,
) -> Option<BootstrapProbeMetadata> {
    let trimmed_host = host.trim();
    if trimmed_host.is_empty() || bootstrap_port == 0 {
        return None;
    }

    timeout(probe_timeout, async move {
        let addr: SocketAddr = match format!("{trimmed_host}:{bootstrap_port}").parse() {
            Ok(sock) => sock,
            Err(_) => {
                let mut addrs = tokio::net::lookup_host((trimmed_host, bootstrap_port))
                    .await
                    .ok()?;
                addrs.next()?
            }
        };

        let mut stream = TcpStream::connect(addr).await.ok()?;
        let _ = stream.set_nodelay(true);

        let request = format!(
            "GET /api/v1/bootstrap HTTP/1.1\r\nHost: {trimmed_host}:{bootstrap_port}\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
        );
        stream.write_all(request.as_bytes()).await.ok()?;
        stream.flush().await.ok()?;

        let mut raw = Vec::with_capacity(2048);
        let mut buf = [0u8; 1024];
        const MAX_RESPONSE_BYTES: usize = 128 * 1024;
        loop {
            let n = stream.read(&mut buf).await.ok()?;
            if n == 0 {
                break;
            }
            if raw.len() + n > MAX_RESPONSE_BYTES {
                return None;
            }
            raw.extend_from_slice(&buf[..n]);
            if let Some(body) = try_extract_complete_http_body(&raw) {
                return serde_json::from_slice::<BootstrapProbeMetadata>(&body).ok();
            }
        }

        let body = extract_http_body_on_eof(&raw)?;
        serde_json::from_slice::<BootstrapProbeMetadata>(&body).ok()
    })
    .await
    .ok()
    .flatten()
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn parse_http_headers(header_bytes: &[u8]) -> Option<(u16, Option<usize>, bool)> {
    let header_str = std::str::from_utf8(header_bytes).ok()?;
    let mut lines = header_str.split("\r\n");
    let status_line = lines.next()?;
    let status_code = status_line.split_whitespace().nth(1)?.parse::<u16>().ok()?;
    if !(200..=299).contains(&status_code) {
        return None;
    }

    let mut content_length = None;
    let mut chunked = false;
    for line in lines {
        if let Some((name, val)) = line.split_once(':') {
            let name_lower = name.trim().to_ascii_lowercase();
            let val_trimmed = val.trim();
            if name_lower == "content-length" {
                content_length = val_trimmed.parse::<usize>().ok();
            } else if name_lower == "transfer-encoding"
                && val_trimmed.to_ascii_lowercase().contains("chunked")
            {
                chunked = true;
            }
        }
    }
    Some((status_code, content_length, chunked))
}

fn try_extract_complete_http_body(raw: &[u8]) -> Option<Vec<u8>> {
    let header_end = find_header_end(raw)?;
    let (_, content_length, chunked) = parse_http_headers(&raw[..header_end])?;
    let body_slice = &raw[header_end + 4..];

    if let Some(len) = content_length {
        if body_slice.len() >= len {
            return Some(body_slice[..len].to_vec());
        }
        return None;
    }
    if chunked {
        return decode_chunked_body(body_slice);
    }
    None
}

fn extract_http_body_on_eof(raw: &[u8]) -> Option<Vec<u8>> {
    let header_end = find_header_end(raw)?;
    let (_, content_length, chunked) = parse_http_headers(&raw[..header_end])?;
    let body_slice = &raw[header_end + 4..];
    if chunked {
        return decode_chunked_body(body_slice);
    }
    if let Some(len) = content_length {
        if body_slice.len() < len {
            return None;
        }
        return Some(body_slice[..len].to_vec());
    }
    Some(body_slice.to_vec())
}

fn decode_chunked_body(mut input: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    loop {
        let crlf = input.windows(2).position(|w| w == b"\r\n")?;
        let size_str = std::str::from_utf8(&input[..crlf]).ok()?.trim();
        let size_hex = size_str.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_hex, 16).ok()?;
        input = &input[crlf + 2..];
        if size == 0 {
            return Some(out);
        }
        if input.len() < size + 2 {
            return None;
        }
        out.extend_from_slice(&input[..size]);
        if &input[size..size + 2] != b"\r\n" {
            return None;
        }
        input = &input[size + 2..];
    }
}
