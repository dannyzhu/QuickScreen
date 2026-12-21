//! Cross-platform `IddCx` Virtual Display Driver (VDD) protocol framing,
//! driver device matching, and native 16:9 `DEVMODE` candidate selection.

use serde::{Deserialize, Serialize};

/// Known named control pipes exposed by QuickScreenVDD / Virtual-Display-Driver / MttVDD.
pub const QUICKSCREEN_VDD_PIPE: &str = r"\\.\pipe\QuickScreenVddControl";
pub const MTT_VDD_PIPE: &str = r"\\.\pipe\MTTVirtualDisplayPipe";

pub const VDD_CONTROL_PIPES: &[&str] = &[QUICKSCREEN_VDD_PIPE, MTT_VDD_PIPE];

/// Encodes a command string for `Virtual-Display-Driver` (`MttVDD.dll` `\\.\pipe\MTTVirtualDisplayPipe`),
/// which parses NUL-terminated UTF-16LE wide strings (e.g. `L"SETDISPLAYCOUNT 1\0"`).
pub fn encode_mtt_vdd_pipe_command(cmd: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity((cmd.len() + 1) * 2);
    for unit in cmd.encode_utf16().chain(std::iter::once(0u16)) {
        out.extend_from_slice(&unit.to_le_bytes());
    }
    out
}

/// Substrings matching installed IddCx virtual display adapters / monitor friendly names.
pub const VDD_DEVICE_MATCHERS: &[&str] = &[
    "quickscreenvdd",
    "quickscreen virtual",
    "virtual-display-driver",
    "virtual display driver",
    "mttvdd",
    "iddsampledriver",
    "iddcx",
];

/// Relative path (from app directory / resource dir) for the elevated VDD installer script.
pub const VDD_INSTALL_SCRIPT_REL_PATH: &str = r"vdd\install-vdd.ps1";

/// VDD control command sent over the named control pipe (newline-delimited JSON).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum VddPipeCommand {
    /// Query driver status & active virtual monitor count.
    Status,
    /// Hot-plug a virtual monitor with exact pixel dimensions, refresh rate, and DPI scale.
    AddMonitor {
        monitor_index: u32,
        width: u32,
        height: u32,
        refresh_hz: u32,
        scale_percent: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        label: Option<String>,
    },
    /// Update mode / DPI scale of an existing virtual monitor.
    UpdateMode {
        monitor_index: u32,
        width: u32,
        height: u32,
        refresh_hz: u32,
        scale_percent: u32,
    },
    /// Unplug a virtual monitor cleanly on teardown.
    RemoveMonitor { monitor_index: u32 },
}

/// Response returned by the VDD control pipe.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VddPipeResponse {
    pub ok: bool,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub monitor_index: Option<u32>,
    #[serde(default)]
    pub message: Option<String>,
}

/// Encodes a [`VddPipeCommand`] as a newline-terminated JSON line.
pub fn encode_pipe_command(cmd: &VddPipeCommand) -> Result<Vec<u8>, String> {
    let mut bytes = serde_json::to_vec(cmd).map_err(|e| format!("serialize VDD command: {e}"))?;
    bytes.push(b'\n');
    Ok(bytes)
}

/// Decodes a newline-terminated JSON [`VddPipeResponse`].
pub fn decode_pipe_response(raw: &[u8]) -> Result<VddPipeResponse, String> {
    let trimmed = std::str::from_utf8(raw)
        .map_err(|e| format!("invalid UTF-8 from VDD pipe: {e}"))?
        .trim();
    serde_json::from_str::<VddPipeResponse>(trimmed)
        .map_err(|e| format!("invalid JSON from VDD pipe: {e}"))
}

/// Returns `true` if a display adapter name, monitor friendly name, or PnP hardware ID
/// matches one of the supported IddCx Virtual Display Drivers.
pub fn matches_vdd_device_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    VDD_DEVICE_MATCHERS.iter().any(|m| lower.contains(m))
}

/// Display mode candidate (pure-Rust representation of a Win32 `DEVMODEW` entry).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DisplayModeCandidate {
    pub width: u32,
    pub height: u32,
    pub refresh_hz: u32,
    pub bits_per_pixel: u32,
}

impl DisplayModeCandidate {
    /// Returns `true` if `width : height` is 16:9 within a 1% tolerance (zero stretch).
    pub fn is_16_by_9(&self) -> bool {
        if self.width == 0 || self.height == 0 {
            return false;
        }
        let ratio = self.width as f64 / self.height as f64;
        let target = 16.0 / 9.0;
        (ratio - target).abs() / target <= 0.01
    }
}

/// Prefer an exact aspect ratio, then the largest resolution that fits,
/// then the closest refresh. Never stretch a desktop to fit another shape.
pub fn best_extended_mode(
    candidates: &[DisplayModeCandidate],
    width: u32,
    height: u32,
    hz: u32,
) -> Option<DisplayModeCandidate> {
    candidates
        .iter()
        .copied()
        .filter(|m| {
            m.bits_per_pixel == 32
                && m.width >= 240
                && m.height >= 240
                && m.width <= width
                && m.height <= height
                && m.refresh_hz >= 24
        })
        .min_by_key(|m| {
            let x = m.width as f64 * height as f64;
            let y = m.height as f64 * width as f64;
            let deviation = ((x - y).abs() / x.max(y) * 1000.).round() as u32;
            (
                deviation.saturating_sub(3),
                std::cmp::Reverse(m.width as u64 * m.height as u64),
                m.refresh_hz.abs_diff(hz),
            )
        })
}

/// Selects the highest native 16:9 display mode within `(max_width, max_height)` (if specified),
/// preferring 32-bit color, highest pixel count, and refresh rate closest to 60 Hz (preferring >= 60 Hz).
///
/// Guarantees zero stretch (only exact 16:9 modes within 1% tolerance are considered).
pub fn select_best_native_16x9_mode(
    candidates: &[DisplayModeCandidate],
    max_width: Option<u32>,
    max_height: Option<u32>,
) -> Option<DisplayModeCandidate> {
    candidates
        .iter()
        .copied()
        .filter(|m| m.is_16_by_9())
        .filter(|m| m.bits_per_pixel >= 24)
        .filter(|m| max_width.map_or(true, |mw| m.width <= mw))
        .filter(|m| max_height.map_or(true, |mh| m.height <= mh))
        .max_by(|a, b| {
            let area_a = (a.width as u64) * (a.height as u64);
            let area_b = (b.width as u64) * (b.height as u64);
            area_a
                .cmp(&area_b)
                .then_with(|| (a.bits_per_pixel == 32).cmp(&(b.bits_per_pixel == 32)))
                .then_with(|| {
                    // Prefer 60Hz exact, then >= 60Hz closest to 60, then highest < 60
                    let score = |hz: u32| -> (u8, i32) {
                        if hz == 60 {
                            (3, 0)
                        } else if hz > 60 {
                            (2, -(hz as i32 - 60))
                        } else {
                            (1, hz as i32)
                        }
                    };
                    score(a.refresh_hz).cmp(&score(b.refresh_hz))
                })
        })
}

/// Maps virtual display preset specs `(width, height, refresh_hz, scale_percent)` from canonical key.
pub fn vdd_preset_params(preset_key: &str) -> (u32, u32, u32, u32) {
    match preset_key {
        "1080p60" | "hd1080p60" => (1920, 1080, 60, 100),
        "4k_hidpi" | "uhd4k_hidpi" | "uhd4kHiDPI" => (3840, 2160, 60, 200),
        "4k_2k_hidpi" | "uhd4k_2k_hidpi" | "uhd4k2kHiDPI" => (3840, 2160, 60, 150),
        "4k60" | "uhd4k60" => (3840, 2160, 60, 100),
        _ => (1920, 1080, 60, 100),
    }
}

/// Windows expresses per-source scaling in increments relative to its recommendation.
pub fn relative_scale(percent: u32, min: i32, max: i32) -> Option<i32> {
    let index = [100, 125, 150, 175, 200].iter().position(|&p| p == percent)?;
    min.checked_add(index as i32).filter(|&value| value <= max)
}

#[cfg(test)]
mod tests {
    #[test]
    fn unsupported_virtual_sizes_prefer_same_shape_over_4k_and_keep_portrait() {
        let mode = |width, height| DisplayModeCandidate {
            width,
            height,
            refresh_hz: 60,
            bits_per_pixel: 32,
        };
        let modes = [
            mode(3840, 2160),
            mode(1920, 1080),
            mode(1920, 1200),
            mode(1080, 1920),
        ];
        assert_eq!(best_extended_mode(&modes, 2560, 1600, 60), Some(modes[2]));
        assert_eq!(best_extended_mode(&modes, 2160, 3840, 60), Some(modes[3]));
        assert_eq!(best_extended_mode(&modes, 3840, 2160, 60), Some(modes[0]));
    }

    #[test]
    fn distinct_4k_presets_respect_supported_scaling_range() {
        assert_eq!(super::relative_scale(100, -2, 2), Some(-2));
        assert_eq!(super::relative_scale(150, -2, 2), Some(0));
        assert_eq!(super::relative_scale(200, -2, 2), Some(2));
        assert_eq!(super::relative_scale(200, -2, 1), None);
    }

    use super::*;

    #[test]
    fn encodes_and_decodes_vdd_pipe_protocol() {
        let cmd = VddPipeCommand::AddMonitor {
            monitor_index: 0,
            width: 3840,
            height: 2160,
            refresh_hz: 60,
            scale_percent: 200,
            label: Some("QuickScreen Virtual 4K".into()),
        };
        let encoded = encode_pipe_command(&cmd).unwrap();
        assert!(encoded.ends_with(b"\n"));
        let decoded: VddPipeCommand =
            serde_json::from_slice(&encoded[..encoded.len() - 1]).unwrap();
        assert_eq!(decoded, cmd);

        let resp_raw = br#"{"ok":true,"version":"1.2.0","monitorIndex":0,"message":"attached"}"#;
        let resp = decode_pipe_response(resp_raw).unwrap();
        assert!(resp.ok);
        assert_eq!(resp.version.as_deref(), Some("1.2.0"));
        assert_eq!(resp.monitor_index, Some(0));
    }

    #[test]
    fn matches_known_iddcx_vdd_driver_names() {
        assert!(matches_vdd_device_name("QuickScreenVDD Virtual Monitor"));
        assert!(matches_vdd_device_name("Virtual-Display-Driver HDR"));
        assert!(matches_vdd_device_name("MttVDD IddCx Adapter"));
        assert!(!matches_vdd_device_name("NVIDIA GeForce RTX 4080"));
        assert!(!matches_vdd_device_name("Generic PnP Monitor"));
    }

    #[test]
    fn selects_highest_native_16x9_mode_with_zero_stretch() {
        let modes = vec![
            // 16:10 native laptop panel (must be ignored!)
            DisplayModeCandidate {
                width: 2560,
                height: 1600,
                refresh_hz: 120,
                bits_per_pixel: 32,
            },
            // 16:9 1080p @ 60Hz
            DisplayModeCandidate {
                width: 1920,
                height: 1080,
                refresh_hz: 60,
                bits_per_pixel: 32,
            },
            // 16:9 1440p @ 60Hz
            DisplayModeCandidate {
                width: 2560,
                height: 1440,
                refresh_hz: 60,
                bits_per_pixel: 32,
            },
            // 16:9 1440p @ 120Hz
            DisplayModeCandidate {
                width: 2560,
                height: 1440,
                refresh_hz: 120,
                bits_per_pixel: 32,
            },
            // 16:9 4K @ 60Hz
            DisplayModeCandidate {
                width: 3840,
                height: 2160,
                refresh_hz: 60,
                bits_per_pixel: 32,
            },
        ];

        // Uncapped picks 4K @ 60Hz
        let best_4k = select_best_native_16x9_mode(&modes, None, None).unwrap();
        assert_eq!((best_4k.width, best_4k.height, best_4k.refresh_hz), (3840, 2160, 60));

        // Capped at 2560x1440 prefers 60Hz over 120Hz for stable 60fps TV capture
        let best_2k = select_best_native_16x9_mode(&modes, Some(2560), Some(1440)).unwrap();
        assert_eq!((best_2k.width, best_2k.height, best_2k.refresh_hz), (2560, 1440, 60));

        // Capped at 1080p picks 1920x1080 @ 60Hz
        let best_1080 = select_best_native_16x9_mode(&modes, Some(1920), Some(1080)).unwrap();
        assert_eq!((best_1080.width, best_1080.height, best_1080.refresh_hz), (1920, 1080, 60));

        // Non-16:9-only display returns None (triggers VDD 16:9 fallback if installed)
        let non_16x9 = vec![
            DisplayModeCandidate {
                width: 2560,
                height: 1600,
                refresh_hz: 60,
                bits_per_pixel: 32,
            },
            DisplayModeCandidate {
                width: 1920,
                height: 1200,
                refresh_hz: 60,
                bits_per_pixel: 32,
            },
        ];
        assert!(select_best_native_16x9_mode(&non_16x9, None, None).is_none());
    }

    #[test]
    fn maps_all_four_vdd_presets_to_expected_resolution_and_dpi_scale() {
        assert_eq!(vdd_preset_params("1080p60"), (1920, 1080, 60, 100));
        assert_eq!(vdd_preset_params("4k_hidpi"), (3840, 2160, 60, 200));
        assert_eq!(vdd_preset_params("4k_2k_hidpi"), (3840, 2160, 60, 150));
        assert_eq!(vdd_preset_params("4k60"), (3840, 2160, 60, 100));
    }

    #[test]
    fn encodes_mtt_vdd_wide_utf16le_pipe_commands_with_nul() {
        let bytes = encode_mtt_vdd_pipe_command("SETDISPLAYCOUNT 1");
        let expected: Vec<u8> = "SETDISPLAYCOUNT 1"
            .encode_utf16()
            .chain(std::iter::once(0u16))
            .flat_map(u16::to_le_bytes)
            .collect();
        assert_eq!(bytes, expected);
        assert!(bytes.ends_with(&[0, 0]));
    }
}
