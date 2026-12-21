use crate::{DiscoveredDevice, VideoCodec, VirtualDisplayPreset};
use serde::{Deserialize, Serialize};

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DisplayOptions {
    #[serde(default)]
    pub quality: Option<crate::StreamQualityTier>,
    pub tier: u32,  // 0 auto; 1080/1440 limit the short edge
    pub scale: u32, // 0 auto; 100/150/200 percent
}
impl DiscoveredDevice {
    pub fn matched_display(
        &self,
        options: DisplayOptions,
        codec: Option<VideoCodec>,
    ) -> Option<VirtualDisplayPreset> {
        let (size, hz) = self.display_px.as_ref()?.split_once('@')?;
        let (w, h) = size.split_once('x')?;
        self.resolve_pixels(
            w.parse().ok()?,
            h.parse().ok()?,
            hz.parse().ok()?,
            0,
            options,
            codec,
        )
    }

    pub fn resolve_pixels(
        &self,
        w: u32,
        h: u32,
        hz: u32,
        logical_width: u32,
        options: DisplayOptions,
        codec: Option<VideoCodec>,
    ) -> Option<VirtualDisplayPreset> {
        if !(240..=32768).contains(&w) || !(240..=32768).contains(&h) || !(1..=1000).contains(&hz) {
            return None;
        }
        let cap = codec
            .map(|c| self.resolution_spec_for_codec(c))
            .unwrap_or_else(|| self.resolution_spec());
        let factor = (cap.width.min(3840) as f64 / w.max(h) as f64)
            .min(cap.height.min(2160) as f64 / w.min(h) as f64)
            .min(1.);
        let factor = match options.tier {
            1080 | 1440 => factor.min(options.tier as f64 / w.min(h) as f64),
            _ => factor,
        };
        let align = |x: u32, limit: u32| {
            let even = ((x as f64 * factor / 2.).round() as u32) * 2;
            even.min(x.min(limit) & !1)
        };
        let (long, short) = (cap.width.min(3840), cap.height.min(2160));
        let (width, height) = if w >= h {
            (align(w, long), align(h, short))
        } else {
            (align(w, short), align(h, long))
        };
        if width.min(height) < 240 {
            return None;
        }
        let scale = match options.scale {
            100 | 150 | 200 => options.scale,
            _ if logical_width > 0 => [100u32, 150, 200]
                .into_iter()
                .min_by_key(|s| s.abs_diff(width * 100 / logical_width))?,
            _ if width.min(height) >= 1800 => 200,
            _ => 100,
        };
        let scale = if width.min(height) < 810 {
            100
        } else if width.min(height) < 1080 {
            scale.min(150)
        } else {
            scale
        };
        Some(VirtualDisplayPreset::Matched {
            width,
            height,
            hz: hz.min(60).min(cap.refresh_rate_hz),
            scale,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DisplayModePreview {
    pub tier: u32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayMatch {
    pub current_id: String,
    pub choices: Vec<quickscreen_core::session::DisplayTarget>,
    pub options: DisplayOptions,
    pub modes: Vec<DisplayModePreview>,
    pub resolved_scale: u32,
    pub actual: Option<DisplayModePreview>,
    pub actual_scale: u32,
}
