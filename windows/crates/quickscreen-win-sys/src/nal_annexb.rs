//! Cross-platform H.264 / H.265 Annex-B NAL parser, CSD+IDR splitter,
//! aspect-preserving even-dimension scaler, and BGRA -> NV12 planar converter.

use quickscreen_win_kit::VideoCodec;

/// Video codec supported by the Annex-B NAL parser and splitter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AnnexBCodec {
    H264,
    H265,
}

impl From<VideoCodec> for AnnexBCodec {
    fn from(codec: VideoCodec) -> Self {
        match codec {
            VideoCodec::H264 => Self::H264,
            VideoCodec::H265 => Self::H265,
        }
    }
}

impl From<AnnexBCodec> for VideoCodec {
    fn from(codec: AnnexBCodec) -> Self {
        match codec {
            AnnexBCodec::H264 => VideoCodec::H264,
            AnnexBCodec::H265 => VideoCodec::H265,
        }
    }
}

/// 4-byte Annex-B start code prefix.
pub const ANNEXB_START_CODE_4: [u8; 4] = [0x00, 0x00, 0x00, 0x01];

/// Classification of a single parsed NAL unit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NalKind {
    /// H.265 Video Parameter Set (type 32).
    Vps,
    /// H.264 SPS (type 7) or H.265 SPS (type 33).
    Sps,
    /// H.264 PPS (type 8) or H.265 PPS (type 34).
    Pps,
    /// Random-access keyframe slice (H.264 IDR=5; H.265 IDR_W_RADL=19, IDR_N_LP=20, CRA=21).
    KeyFrameSlice,
    /// Any other VCL or non-VCL NAL unit (P-slice, SEI, AUD, etc.).
    Other,
}

impl NalKind {
    pub fn is_parameter_set(self) -> bool {
        matches!(self, NalKind::Vps | NalKind::Sps | NalKind::Pps)
    }

    pub fn is_keyframe(self) -> bool {
        matches!(self, NalKind::KeyFrameSlice)
    }
}

/// A borrowed view of one NAL unit (without its leading start code).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NalUnit<'a> {
    pub nal_type: u8,
    pub kind: NalKind,
    pub payload: &'a [u8],
}

/// A single output frame emitted by [`AnnexBStreamSplitter`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SplitAnnexBFrame {
    pub is_codec_config: bool,
    pub is_keyframe: bool,
    pub annexb_data: Vec<u8>,
}

/// Extracts the NAL unit type byte for the given codec.
pub fn parse_nal_type(codec: AnnexBCodec, payload: &[u8]) -> Option<u8> {
    let first = *payload.first()?;
    match codec {
        AnnexBCodec::H264 => Some(first & 0x1F),
        AnnexBCodec::H265 => Some((first >> 1) & 0x3F),
    }
}

/// Classifies a NAL unit type for H.264 or H.265.
pub fn classify_nal_type(codec: AnnexBCodec, nal_type: u8) -> NalKind {
    match codec {
        AnnexBCodec::H264 => match nal_type {
            7 => NalKind::Sps,
            8 => NalKind::Pps,
            5 => NalKind::KeyFrameSlice,
            _ => NalKind::Other,
        },
        AnnexBCodec::H265 => match nal_type {
            32 => NalKind::Vps,
            33 => NalKind::Sps,
            34 => NalKind::Pps,
            19 | 20 | 21 => NalKind::KeyFrameSlice,
            _ => NalKind::Other,
        },
    }
}

/// Finds the next Annex-B start code (`00 00 01` or `00 00 00 01`) starting at or after `from`.
/// Returns `(start_code_offset, start_code_len)`.
fn find_start_code(data: &[u8], from: usize) -> Option<(usize, usize)> {
    let len = data.len();
    if from + 3 > len {
        return None;
    }
    let mut i = from;
    while i + 2 < len {
        if data[i] == 0x00 && data[i + 1] == 0x00 {
            if data[i + 2] == 0x01 {
                return Some((i, 3));
            }
            if i + 3 < len && data[i + 2] == 0x00 && data[i + 3] == 0x01 {
                return Some((i, 4));
            }
        }
        i += 1;
    }
    None
}

/// Parses an Annex-B byte stream (supporting mixed 3-byte and 4-byte start codes)
/// into individual NAL units (start codes stripped).
pub fn parse_annexb_nals<'a>(codec: AnnexBCodec, data: &'a [u8]) -> Vec<NalUnit<'a>> {
    let mut units = Vec::new();
    let Some((mut sc_pos, mut sc_len)) = find_start_code(data, 0) else {
        return units;
    };

    loop {
        let payload_start = sc_pos + sc_len;
        let next = find_start_code(data, payload_start);
        let payload_end = match next {
            Some((next_pos, _)) => next_pos,
            None => data.len(),
        };

        // Trim any trailing zero-byte padding before the next 3-byte start code if present
        let mut trimmed_end = payload_end;
        while trimmed_end > payload_start && data[trimmed_end - 1] == 0x00 {
            // Only strip trailing zeros that belong to zero_byte padding before a start code
            if next.is_some() {
                trimmed_end -= 1;
            } else {
                break;
            }
        }

        let payload = &data[payload_start..trimmed_end];
        if let Some(nal_type) = parse_nal_type(codec, payload) {
            units.push(NalUnit {
                nal_type,
                kind: classify_nal_type(codec, nal_type),
                payload,
            });
        }

        match next {
            Some((next_pos, next_len)) => {
                sc_pos = next_pos;
                sc_len = next_len;
            }
            None => break,
        }
    }

    units
}

/// Converts an AVCC / HVCC length-prefixed NAL buffer into a 4-byte-start-code Annex-B stream.
///
/// `length_size` is typically `4` (must be in `1..=4`).
pub fn length_prefixed_to_annexb(data: &[u8], length_size: usize) -> Result<Vec<u8>, &'static str> {
    if !(1..=4).contains(&length_size) {
        return Err("length_size must be in 1..=4");
    }
    let mut out = Vec::with_capacity(data.len() + 16);
    let mut offset = 0usize;
    while offset < data.len() {
        if offset + length_size > data.len() {
            return Err("truncated NAL length prefix");
        }
        let mut nal_len = 0usize;
        for b in &data[offset..offset + length_size] {
            nal_len = (nal_len << 8) | (*b as usize);
        }
        offset += length_size;
        if nal_len == 0 {
            continue;
        }
        if offset + nal_len > data.len() {
            return Err("truncated NAL unit payload");
        }
        out.extend_from_slice(&ANNEXB_START_CODE_4);
        out.extend_from_slice(&data[offset..offset + nal_len]);
        offset += nal_len;
    }
    Ok(out)
}

/// Stateful Annex-B splitter that separates parameter sets (`VPS`/`SPS`/`PPS`) from VCL slices,
/// caches the latest Codec Specific Data (CSD), and guarantees a standalone `CODEC_CONFIG`
/// (`is_codec_config = true, is_keyframe = false`) frame is emitted immediately before every
/// keyframe (`is_codec_config = false, is_keyframe = true`).
#[derive(Debug, Clone)]
pub struct AnnexBStreamSplitter {
    codec: AnnexBCodec,
    cached_vps: Option<Vec<u8>>,
    cached_sps: Option<Vec<u8>>,
    cached_pps: Option<Vec<u8>>,
    cached_csd: Option<Vec<u8>>,
}

impl AnnexBStreamSplitter {
    pub fn new(codec: AnnexBCodec) -> Self {
        Self {
            codec,
            cached_vps: None,
            cached_sps: None,
            cached_pps: None,
            cached_csd: None,
        }
    }

    pub fn codec(&self) -> AnnexBCodec {
        self.codec
    }

    /// Returns the most recently assembled Annex-B CSD bytes (`SPS+PPS` for H.264,
    /// `VPS+SPS+PPS` for H.265) if complete.
    pub fn cached_csd(&self) -> Option<&[u8]> {
        self.cached_csd.as_deref()
    }

    /// Builds a standalone `CODEC_CONFIG` frame from the cached CSD (useful for reconnect resume).
    pub fn build_cached_csd_frame(&self) -> Option<SplitAnnexBFrame> {
        self.cached_csd.as_ref().map(|csd| SplitAnnexBFrame {
            is_codec_config: true,
            is_keyframe: false,
            annexb_data: csd.clone(),
        })
    }

    /// Splits a length-prefixed (AVCC/HVCC) access unit by first converting to Annex-B.
    pub fn process_length_prefixed(
        &mut self,
        data: &[u8],
        length_size: usize,
        hint_keyframe: bool,
    ) -> Result<Vec<SplitAnnexBFrame>, &'static str> {
        let annexb = length_prefixed_to_annexb(data, length_size)?;
        Ok(self.process_annexb(&annexb, hint_keyframe))
    }

    /// Processes one encoded access unit in Annex-B format and returns 0, 1, or 2 normalized
    /// [`SplitAnnexBFrame`]s:
    /// - On keyframe (or `hint_keyframe`): emits `[CODEC_CONFIG, KEYFRAME]` if CSD is available.
    /// - On non-keyframe VCL: emits `[FRAME]` (parameter sets stripped from payload but cached).
    /// - On parameter-set-only buffer: updates cache and emits `[CODEC_CONFIG]` if CSD is complete.
    pub fn process_annexb(&mut self, data: &[u8], hint_keyframe: bool) -> Vec<SplitAnnexBFrame> {
        let nals = parse_annexb_nals(self.codec, data);
        if nals.is_empty() {
            return Vec::new();
        }

        let mut saw_param_set = false;
        let mut has_keyframe_nal = false;
        let mut frame_payload = Vec::with_capacity(data.len());

        for nal in nals {
            match nal.kind {
                NalKind::Vps => {
                    self.cached_vps = Some(nal.payload.to_vec());
                    saw_param_set = true;
                }
                NalKind::Sps => {
                    self.cached_sps = Some(nal.payload.to_vec());
                    saw_param_set = true;
                }
                NalKind::Pps => {
                    self.cached_pps = Some(nal.payload.to_vec());
                    saw_param_set = true;
                }
                NalKind::KeyFrameSlice => {
                    has_keyframe_nal = true;
                    frame_payload.extend_from_slice(&ANNEXB_START_CODE_4);
                    frame_payload.extend_from_slice(nal.payload);
                }
                NalKind::Other => {
                    frame_payload.extend_from_slice(&ANNEXB_START_CODE_4);
                    frame_payload.extend_from_slice(nal.payload);
                }
            }
        }

        if saw_param_set {
            self.rebuild_cached_csd();
        }

        let mut out = Vec::with_capacity(2);
        let is_keyframe = has_keyframe_nal || (hint_keyframe && !frame_payload.is_empty());

        if frame_payload.is_empty() {
            // Parameter-set-only access unit: emit standalone CODEC_CONFIG if ready.
            if saw_param_set {
                if let Some(csd_frame) = self.build_cached_csd_frame() {
                    out.push(csd_frame);
                }
            }
            return out;
        }

        if is_keyframe {
            if let Some(csd_frame) = self.build_cached_csd_frame() {
                out.push(csd_frame);
            }
        }

        out.push(SplitAnnexBFrame {
            is_codec_config: false,
            is_keyframe,
            annexb_data: frame_payload,
        });

        out
    }

    fn rebuild_cached_csd(&mut self) {
        let mut buf = Vec::new();
        match self.codec {
            AnnexBCodec::H264 => {
                if let (Some(sps), Some(pps)) = (&self.cached_sps, &self.cached_pps) {
                    buf.extend_from_slice(&ANNEXB_START_CODE_4);
                    buf.extend_from_slice(sps);
                    buf.extend_from_slice(&ANNEXB_START_CODE_4);
                    buf.extend_from_slice(pps);
                    self.cached_csd = Some(buf);
                }
            }
            AnnexBCodec::H265 => {
                if let (Some(vps), Some(sps), Some(pps)) =
                    (&self.cached_vps, &self.cached_sps, &self.cached_pps)
                {
                    buf.extend_from_slice(&ANNEXB_START_CODE_4);
                    buf.extend_from_slice(vps);
                    buf.extend_from_slice(&ANNEXB_START_CODE_4);
                    buf.extend_from_slice(sps);
                    buf.extend_from_slice(&ANNEXB_START_CODE_4);
                    buf.extend_from_slice(pps);
                    self.cached_csd = Some(buf);
                }
            }
        }
    }
}

/// Rounds dimensions down to the nearest even integer (minimum 2) for 4:2:0 YUV / NV12 encoders.
pub fn ensure_even_dimensions(width: u32, height: u32) -> (u32, u32) {
    let w = (width & !1).max(2);
    let h = (height & !1).max(2);
    (w, h)
}

/// Rounds dimensions to macroblock-friendly alignment (`width % 16 == 0`, `height % 8 == 0`, min `16x16`)
/// so Windows Media Foundation (`CMSH264EncoderMFT`) and hardware H.264/H.265 codecs never reject
/// odd-stride NV12 buffers (e.g. `1892x1080` -> `1888x1080`; `1920x1080`, `2560x1440`, `3840x2160` unchanged).
pub fn ensure_macroblock_dimensions(width: u32, height: u32) -> (u32, u32) {
    let w = ((width / 16) * 16).max(16);
    let h = ((height / 8) * 8).max(16);
    (w, h)
}

/// Computes the largest macroblock-aligned (`width % 16 == 0`, `height % 8 == 0`) `(width, height)`
/// that fits inside `(max_width, max_height)` while preserving `src_width : src_height` aspect ratio
/// without stretching.
pub fn fit_macroblock_dimensions(
    src_width: u32,
    src_height: u32,
    max_width: u32,
    max_height: u32,
    allow_upscale: bool,
) -> (u32, u32) {
    let (max_w, max_h) = ensure_macroblock_dimensions(max_width, max_height);
    if src_width == 0 || src_height == 0 {
        return (max_w, max_h);
    }

    let sw = src_width as f64;
    let sh = src_height as f64;
    let mw = max_w as f64;
    let mh = max_h as f64;

    let mut scale = (mw / sw).min(mh / sh);
    if !allow_upscale {
        scale = scale.min(1.0);
    }

    let raw_w = (sw * scale).round().max(16.0) as u32;
    let raw_h = (sh * scale).round().max(16.0) as u32;

    let w_down = ((raw_w / 16) * 16).clamp(16, max_w);
    let w_up = (((raw_w + 15) / 16) * 16).min(max_w).max(16);
    let h_down = ((raw_h / 8) * 8).clamp(16, max_h);
    let h_up = (((raw_h + 7) / 8) * 8).min(max_h).max(16);

    let target_aspect = sw / sh;
    let candidates = [
        (w_down, h_down),
        (w_up, h_down),
        (w_down, h_up),
        (w_up, h_up),
    ];

    let mut best = (w_down, h_down);
    let mut best_err = f64::MAX;
    for &(cw, ch) in &candidates {
        if cw > max_w || ch > max_h || cw < 16 || ch < 16 {
            continue;
        }
        let err = ((cw as f64 / ch as f64) - target_aspect).abs();
        if err < best_err {
            best_err = err;
            best = (cw, ch);
        }
    }

    best
}

/// Computes the largest even-dimension `(width, height)` that fits inside `(max_width, max_height)`
/// while preserving `src_width : src_height` aspect ratio with zero stretch.
///
/// Guarantees:
/// - `out_w % 2 == 0 && out_h % 2 == 0`
/// - `out_w <= max_even_w && out_h <= max_even_h` (when `max >= 2`)
/// - Never upscales beyond `src` if `allow_upscale == false`
pub fn fit_even_dimensions(
    src_width: u32,
    src_height: u32,
    max_width: u32,
    max_height: u32,
    allow_upscale: bool,
) -> (u32, u32) {
    let (max_w, max_h) = ensure_even_dimensions(max_width, max_height);
    if src_width == 0 || src_height == 0 {
        return (max_w, max_h);
    }

    let sw = src_width as f64;
    let sh = src_height as f64;
    let mw = max_w as f64;
    let mh = max_h as f64;

    let mut scale = (mw / sw).min(mh / sh);
    if !allow_upscale {
        scale = scale.min(1.0);
    }

    let raw_w = (sw * scale).round().max(2.0) as u32;
    let raw_h = (sh * scale).round().max(2.0) as u32;

    // Round to nearest even without exceeding bounds
    let even_w = ((raw_w + 1) & !1).min(max_w).max(2);
    let even_h = ((raw_h + 1) & !1).min(max_h).max(2);

    // Choose rounding direction on the non-limiting axis to minimize aspect error
    let target_aspect = sw / sh;
    let candidates = [
        (even_w, even_h),
        (even_w.saturating_sub(2).max(2), even_h),
        (even_w, even_h.saturating_sub(2).max(2)),
    ];

    let mut best = (even_w, even_h);
    let mut best_err = f64::MAX;
    for &(cw, ch) in &candidates {
        if cw > max_w || ch > max_h || cw < 2 || ch < 2 {
            continue;
        }
        let err = ((cw as f64 / ch as f64) - target_aspect).abs();
        if err < best_err {
            best_err = err;
            best = (cw, ch);
        }
    }

    best
}

/// Scales a tightly or strided BGRA8 buffer to `(dst_width, dst_height)` using fast 8-bit/16-bit
/// fixed-point bilinear sampling with a precomputed horizontal lookup table, reusing `dst` to
/// avoid per-frame multi-megabyte heap allocations.
/// Output is tightly packed BGRA8 (`dst_width * dst_height * 4` bytes).
pub fn scale_bgra_bilinear_into(
    src: &[u8],
    src_width: usize,
    src_height: usize,
    src_stride: usize,
    dst_width: usize,
    dst_height: usize,
    dst: &mut Vec<u8>,
) {
    let needed = dst_width * dst_height * 4;
    dst.clear();
    dst.resize(needed, 0);
    if src_width == 0 || src_height == 0 || dst_width == 0 || dst_height == 0 {
        return;
    }
    if src_width == dst_width && src_height == dst_height {
        let row_bytes = dst_width * 4;
        for y in 0..dst_height {
            let s_off = y * src_stride;
            let d_off = y * row_bytes;
            if s_off + row_bytes <= src.len() {
                dst[d_off..d_off + row_bytes].copy_from_slice(&src[s_off..s_off + row_bytes]);
            }
        }
        return;
    }

    let x_scale = src_width as f64 / dst_width as f64;
    let y_scale = src_height as f64 / dst_height as f64;
    let max_x = (src_width - 1) as f64;
    let max_y = (src_height - 1) as f64;

    // Precompute horizontal offsets & Q8 weights once per frame (dst_width entries instead of W*H).
    let mut x_lut: Vec<(usize, usize, u32)> = Vec::with_capacity(dst_width);
    for dx in 0..dst_width {
        let sx_f = ((dx as f64 + 0.5) * x_scale - 0.5).clamp(0.0, max_x);
        let x0 = sx_f.floor() as usize;
        let x1 = (x0 + 1).min(src_width - 1);
        let fx_q8 = (((sx_f - x0 as f64) * 256.0) + 0.5) as u32;
        x_lut.push((x0 * 4, x1 * 4, fx_q8.min(256)));
    }

    let dst_stride = dst_width * 4;
    let src_len = src.len();

    for dy in 0..dst_height {
        let sy_f = ((dy as f64 + 0.5) * y_scale - 0.5).clamp(0.0, max_y);
        let y0 = sy_f.floor() as usize;
        let y1 = (y0 + 1).min(src_height - 1);
        let fy_q8 = ((((sy_f - y0 as f64) * 256.0) + 0.5) as u32).min(256);
        let inv_fy = 256 - fy_q8;

        let row0_off = y0 * src_stride;
        let row1_off = y1 * src_stride;
        if row0_off + src_width * 4 > src_len || row1_off + src_width * 4 > src_len {
            continue;
        }
        let srow0 = &src[row0_off..row0_off + src_width * 4];
        let srow1 = &src[row1_off..row1_off + src_width * 4];
        let drow = &mut dst[dy * dst_stride..(dy + 1) * dst_stride];

        for (dx, &(x0_off, x1_off, fx_q8)) in x_lut.iter().enumerate() {
            let inv_fx = 256 - fx_q8;
            let w00 = inv_fx * inv_fy;
            let w10 = fx_q8 * inv_fy;
            let w01 = inv_fx * fy_q8;
            let w11 = fx_q8 * fy_q8;
            let out_i = dx * 4;

            // Unrolled 4-channel integer bilinear blend (Q16 -> u8 with rounding).
            drow[out_i] = ((srow0[x0_off] as u32 * w00
                + srow0[x1_off] as u32 * w10
                + srow1[x0_off] as u32 * w01
                + srow1[x1_off] as u32 * w11
                + 32768)
                >> 16) as u8;
            drow[out_i + 1] = ((srow0[x0_off + 1] as u32 * w00
                + srow0[x1_off + 1] as u32 * w10
                + srow1[x0_off + 1] as u32 * w01
                + srow1[x1_off + 1] as u32 * w11
                + 32768)
                >> 16) as u8;
            drow[out_i + 2] = ((srow0[x0_off + 2] as u32 * w00
                + srow0[x1_off + 2] as u32 * w10
                + srow1[x0_off + 2] as u32 * w01
                + srow1[x1_off + 2] as u32 * w11
                + 32768)
                >> 16) as u8;
            drow[out_i + 3] = 255;
        }
    }
}

/// Scales a tightly or strided BGRA8 buffer to `(dst_width, dst_height)` using bilinear sampling.
/// Output is tightly packed BGRA8 (`dst_width * dst_height * 4` bytes).
pub fn scale_bgra_bilinear(
    src: &[u8],
    src_width: usize,
    src_height: usize,
    src_stride: usize,
    dst_width: usize,
    dst_height: usize,
) -> Vec<u8> {
    let mut dst = Vec::new();
    scale_bgra_bilinear_into(
        src,
        src_width,
        src_height,
        src_stride,
        dst_width,
        dst_height,
        &mut dst,
    );
    dst
}

/// Converts a BGRA8 image (even `width` and `height`) into planar NV12 (BT.709 studio range).
///
/// Output layout:
/// - `Y` plane: `width * height` bytes
/// - Interleaved `UV` plane: `width * (height / 2)` bytes (2x2 box-averaged chroma)
/// Total size: `width * height * 3 / 2` bytes.
pub fn bgra_to_nv12(bgra: &[u8], width: usize, height: usize, src_stride: usize) -> Vec<u8> {
    let mut out = Vec::new();
    bgra_to_nv12_into(bgra, width, height, src_stride, &mut out);
    out
}

/// In-place / buffer-reusing BGRA8 -> NV12 converter (BT.709 studio swing).
pub fn bgra_to_nv12_into(
    bgra: &[u8],
    width: usize,
    height: usize,
    src_stride: usize,
    out: &mut Vec<u8>,
) {
    assert!(
        width % 2 == 0 && height % 2 == 0,
        "NV12 requires even dimensions, got {width}x{height}"
    );
    let y_plane_len = width * height;
    let uv_plane_len = width * (height / 2);
    let complete = src_stride >= width * 4 && bgra.len() >= src_stride.saturating_mul(height);
    if !complete { out.clear(); }
    out.resize(y_plane_len + uv_plane_len, 0);
    let (y_plane, uv_plane) = out.split_at_mut(y_plane_len);

    // Split only at a chroma row boundary. Read the mapped surface in place
    // and join both lanes before the caller releases the D3D staging texture.
    if complete && width * height >= 3840 * 2000
        && std::thread::available_parallelism().is_ok_and(|n| n.get() >= 4)
    {
        let rows = height / 4 * 2;
        let (first, second) = bgra.split_at(rows * src_stride);
        let (y0, y1) = y_plane.split_at_mut(rows * width);
        let (uv0, uv1) = uv_plane.split_at_mut(rows / 2 * width);
        std::thread::scope(|scope| {
            scope.spawn(|| convert_complete_rows(first, width, rows, src_stride, y0, uv0));
            convert_complete_rows(second, width, height - rows, src_stride, y1, uv1);
        });
    } else if complete && width > 0 {
        convert_complete_rows(bgra, width, height, src_stride, y_plane, uv_plane);
    } else {
        convert_rows(bgra, width, height, src_stride, y_plane, uv_plane);
    }
}

// Walk two source rows at a time while mapped BGRA is hot. Exact row
// slices let LLVM vectorize the luma pass without checking the pitch per pixel.
fn convert_complete_rows(
    bgra: &[u8], width: usize, height: usize, stride: usize,
    y_plane: &mut [u8], uv_plane: &mut [u8],
) {
    for i in 0..height / 2 {
        let base = i * 2 * stride;
        let top = &bgra[base..base + width * 4];
        let bottom = &bgra[base + stride..base + stride + width * 4];
        let y = &mut y_plane[i * 2 * width..(i + 1) * 2 * width];
        let uv = &mut uv_plane[i * width..(i + 1) * width];
        for (row, dst) in [top, bottom].into_iter().zip(y.chunks_exact_mut(width)) {
            for (p, luma) in row.chunks_exact(4).zip(dst) {
                let sum = 47 * p[2] as u16 + 157 * p[1] as u16 + 16 * p[0] as u16;
                *luma = (16 + ((sum + 128) >> 8)).min(235) as u8;
            }
        }
        for ((a,b), dst) in top.chunks_exact(8).zip(bottom.chunks_exact(8)).zip(uv.chunks_exact_mut(2)) {
            let avg = |k: usize| {
                (a[k] as i32 + a[k+4] as i32 + b[k] as i32 + b[k+4] as i32 + 2) >> 2
            };
            let (r,g,b) = (avg(2),avg(1),avg(0));
            dst[0] = (128 + ((-26*r - 87*g + 112*b + 128) >> 8)).clamp(16,240) as u8;
            dst[1] = (128 + ((112*r - 102*g - 10*b + 128) >> 8)).clamp(16,240) as u8;
        }
    }
}

fn convert_rows(bgra: &[u8], width: usize, height: usize, src_stride: usize,
                y_plane: &mut [u8], uv_plane: &mut [u8]) {

    // BT.709 studio-range fixed-point coefficients (scaled by 256):
    // Y  =  16 + ( 47*R + 157*G +  16*B + 128) >> 8
    // Cb = 128 + (-26*R -  87*G + 112*B + 128) >> 8
    // Cr = 128 + (112*R - 102*G -  10*B + 128) >> 8
    for row in 0..height {
        let src_row = row * src_stride;
        let y_row = row * width;
        for col in 0..width {
            let p = src_row + col * 4;
            if p + 2 >= bgra.len() {
                continue;
            }
            let b = bgra[p] as i32;
            let g = bgra[p + 1] as i32;
            let r = bgra[p + 2] as i32;
            let y = 16 + ((47 * r + 157 * g + 16 * b + 128) >> 8);
            y_plane[y_row + col] = y.clamp(16, 235) as u8;
        }
    }

    for row_pair in 0..(height / 2) {
        let r0 = (row_pair * 2) * src_stride;
        let r1 = (row_pair * 2 + 1) * src_stride;
        let uv_row = row_pair * width;

        for col_pair in 0..(width / 2) {
            let x0 = col_pair * 2;
            let x1 = x0 + 1;

            let p00 = r0 + x0 * 4;
            let p10 = r0 + x1 * 4;
            let p01 = r1 + x0 * 4;
            let p11 = r1 + x1 * 4;

            if p11 + 2 >= bgra.len() {
                continue;
            }

            let b = (bgra[p00] as i32 + bgra[p10] as i32 + bgra[p01] as i32 + bgra[p11] as i32 + 2)
                >> 2;
            let g = (bgra[p00 + 1] as i32
                + bgra[p10 + 1] as i32
                + bgra[p01 + 1] as i32
                + bgra[p11 + 1] as i32
                + 2)
                >> 2;
            let r = (bgra[p00 + 2] as i32
                + bgra[p10 + 2] as i32
                + bgra[p01 + 2] as i32
                + bgra[p11 + 2] as i32
                + 2)
                >> 2;

            let u = 128 + ((-26 * r - 87 * g + 112 * b + 128) >> 8);
            let v = 128 + ((112 * r - 102 * g - 10 * b + 128) >> 8);

            let uv_idx = uv_row + col_pair * 2;
            uv_plane[uv_idx] = u.clamp(16, 240) as u8;
            uv_plane[uv_idx + 1] = v.clamp(16, 240) as u8;
        }
    }
}

/// Generates a minimal, structurally valid synthetic H.264 Annex-B SPS+PPS+IDR pair
/// suitable for deterministic host mock previews and unit tests.
pub fn synthetic_h264_annexb_keyframe(frame_index: u32) -> (Vec<u8>, Vec<u8>) {
    // Minimal H.264 Baseline Profile SPS (type 7) and PPS (type 8)
    let mut csd = Vec::new();
    csd.extend_from_slice(&ANNEXB_START_CODE_4);
    csd.extend_from_slice(&[0x67, 0x42, 0xC0, 0x28, 0xD9, 0x00, 0x78, 0x02, 0x27, 0xE5, 0x40]);
    csd.extend_from_slice(&ANNEXB_START_CODE_4);
    csd.extend_from_slice(&[0x68, 0xCE, 0x38, 0x80]);

    // Minimal H.264 IDR slice (type 5) stamped with frame_index
    let mut idr = Vec::new();
    idr.extend_from_slice(&ANNEXB_START_CODE_4);
    idr.extend_from_slice(&[0x65, 0x88, 0x84, 0x00, 0x10]);
    idr.extend_from_slice(&frame_index.to_be_bytes());
    (csd, idr)
}

/// Generates a synthetic H.264 non-IDR P-frame Annex-B slice.
pub fn synthetic_h264_annexb_pframe(frame_index: u32) -> Vec<u8> {
    let mut pframe = Vec::new();
    pframe.extend_from_slice(&ANNEXB_START_CODE_4);
    pframe.extend_from_slice(&[0x41, 0x9A, 0x24, 0x6C]);
    pframe.extend_from_slice(&frame_index.to_be_bytes());
    pframe
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_h264_mixed_3_and_4_byte_start_codes_and_splits_csd_before_idr() {
        let mut raw = Vec::new();
        // 3-byte start code SPS (type 7 = 0x67)
        raw.extend_from_slice(&[0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28]);
        // 4-byte start code PPS (type 8 = 0x68)
        raw.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80]);
        // 3-byte start code IDR (type 5 = 0x65)
        raw.extend_from_slice(&[0x00, 0x00, 0x01, 0x65, 0x88, 0x80, 0x40]);

        let nals = parse_annexb_nals(AnnexBCodec::H264, &raw);
        assert_eq!(nals.len(), 3);
        assert_eq!(nals[0].nal_type, 7);
        assert_eq!(nals[0].kind, NalKind::Sps);
        assert_eq!(nals[1].nal_type, 8);
        assert_eq!(nals[1].kind, NalKind::Pps);
        assert_eq!(nals[2].nal_type, 5);
        assert_eq!(nals[2].kind, NalKind::KeyFrameSlice);

        let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H264);
        let frames = splitter.process_annexb(&raw, false);
        assert_eq!(frames.len(), 2);

        // First frame must be standalone CODEC_CONFIG
        assert!(frames[0].is_codec_config);
        assert!(!frames[0].is_keyframe);
        let csd_nals = parse_annexb_nals(AnnexBCodec::H264, &frames[0].annexb_data);
        assert_eq!(csd_nals.len(), 2);
        assert_eq!(csd_nals[0].kind, NalKind::Sps);
        assert_eq!(csd_nals[1].kind, NalKind::Pps);

        // Second frame must be KEYFRAME with only IDR payload
        assert!(!frames[1].is_codec_config);
        assert!(frames[1].is_keyframe);
        let idr_nals = parse_annexb_nals(AnnexBCodec::H264, &frames[1].annexb_data);
        assert_eq!(idr_nals.len(), 1);
        assert_eq!(idr_nals[0].kind, NalKind::KeyFrameSlice);
    }

    #[test]
    fn reemits_cached_csd_on_subsequent_idr_without_inline_param_sets() {
        let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H264);
        let (csd, idr1) = synthetic_h264_annexb_keyframe(1);
        let mut first = csd.clone();
        first.extend_from_slice(&idr1);

        let f1 = splitter.process_annexb(&first, false);
        assert_eq!(f1.len(), 2);
        assert_eq!(splitter.cached_csd(), Some(csd.as_slice()));

        // P-frame emits single non-config non-keyframe
        let p = synthetic_h264_annexb_pframe(2);
        let f2 = splitter.process_annexb(&p, false);
        assert_eq!(f2.len(), 1);
        assert!(!f2[0].is_codec_config);
        assert!(!f2[0].is_keyframe);

        // Subsequent IDR without inline SPS/PPS (e.g. FORCE_IDR) MUST still emit cached CSD first!
        let (_, idr2) = synthetic_h264_annexb_keyframe(3);
        let f3 = splitter.process_annexb(&idr2, false);
        assert_eq!(f3.len(), 2);
        assert!(f3[0].is_codec_config);
        assert!(!f3[0].is_keyframe);
        assert_eq!(f3[0].annexb_data, csd);
        assert!(!f3[1].is_codec_config);
        assert!(f3[1].is_keyframe);
        assert_eq!(f3[1].annexb_data, idr2);
    }

    #[test]
    fn parses_h265_vps_sps_pps_and_idr_cra_keyframes() {
        // H.265 NAL header byte 0: (nal_type << 1)
        // VPS=32 -> 0x40, SPS=33 -> 0x42, PPS=34 -> 0x44
        // IDR_W_RADL=19 -> 0x26, IDR_N_LP=20 -> 0x28, CRA=21 -> 0x2A
        let mut raw = Vec::new();
        raw.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01]); // VPS
        raw.extend_from_slice(&[0x00, 0x00, 0x01, 0x42, 0x01, 0x01, 0x60]); // SPS
        raw.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xC1, 0x73]); // PPS
        raw.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF, 0x01]); // IDR_W_RADL

        let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H265);
        let frames = splitter.process_annexb(&raw, false);
        assert_eq!(frames.len(), 2);
        assert!(frames[0].is_codec_config);
        assert!(!frames[0].is_keyframe);
        assert!(!frames[1].is_codec_config);
        assert!(frames[1].is_keyframe);

        let csd_nals = parse_annexb_nals(AnnexBCodec::H265, &frames[0].annexb_data);
        assert_eq!(csd_nals.len(), 3);
        assert_eq!(csd_nals[0].nal_type, 32);
        assert_eq!(csd_nals[1].nal_type, 33);
        assert_eq!(csd_nals[2].nal_type, 34);

        // CRA (21 -> 0x2A) and IDR_N_LP (20 -> 0x28) also trigger cached CSD emission
        let cra = [0x00, 0x00, 0x01, 0x2A, 0x01, 0xBB];
        let cra_frames = splitter.process_annexb(&cra, false);
        assert_eq!(cra_frames.len(), 2);
        assert!(cra_frames[0].is_codec_config);
        assert!(cra_frames[1].is_keyframe);

        let idr_nlp = [0x00, 0x00, 0x00, 0x01, 0x28, 0x01, 0xCC];
        let nlp_frames = splitter.process_annexb(&idr_nlp, false);
        assert_eq!(nlp_frames.len(), 2);
        assert!(nlp_frames[0].is_codec_config);
        assert!(nlp_frames[1].is_keyframe);
    }

    #[test]
    fn converts_avcc_length_prefixed_to_annexb() {
        let mut avcc = Vec::new();
        let sps = [0x67u8, 0x42, 0xC0, 0x1F];
        let pps = [0x68u8, 0xCE, 0x3C, 0x80];
        let idr = [0x65u8, 0x88, 0x84];
        for nal in [&sps[..], &pps[..], &idr[..]] {
            avcc.extend_from_slice(&(nal.len() as u32).to_be_bytes());
            avcc.extend_from_slice(nal);
        }

        let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H264);
        let frames = splitter.process_length_prefixed(&avcc, 4, false).unwrap();
        assert_eq!(frames.len(), 2);
        assert!(frames[0].is_codec_config);
        assert!(frames[1].is_keyframe);
    }

    #[test]
    fn aspect_preserving_even_dimensions_never_stretch_or_produce_odd_sizes() {
        // 16:10 laptop display (2560x1600) into 1920x1080 TV -> 1728x1080 (exact 1.6 ratio, even)
        let (w, h) = fit_even_dimensions(2560, 1600, 1920, 1080, false);
        assert_eq!((w, h), (1728, 1080));
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);

        // Ultrawide 21:9 (3440x1440) into 1920x1080 -> width-limited at 1920, height ~804
        let (w, h) = fit_even_dimensions(3440, 1440, 1920, 1080, false);
        assert_eq!(w, 1920);
        assert_eq!(h, 804);
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);

        // Odd window size (1001x703) without upscaling -> 1000x702 (even, preserves ratio)
        let (w, h) = fit_even_dimensions(1001, 703, 1920, 1080, false);
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);
        assert!(w <= 1002 && h <= 704);
        let orig_ratio = 1001.0 / 703.0;
        let out_ratio = w as f64 / h as f64;
        assert!((orig_ratio - out_ratio).abs() < 0.01);

        // Portrait window (600x1200) into 1920x1080 -> 540x1080
        let (w, h) = fit_even_dimensions(600, 1200, 1920, 1080, false);
        assert_eq!((w, h), (540, 1080));
    }

    #[test]
    fn macroblock_dimensions_align_width_16_and_height_8_without_distortion() {
        // Resized Win11 VM window 1892x1080 -> 1888x1080 (16x8 aligned for CMSH264EncoderMFT)
        assert_eq!(fit_macroblock_dimensions(1892, 1080, 1920, 1080, false), (1888, 1080));
        // Standard 16:9 and 16:10 sizes remain exact
        assert_eq!(fit_macroblock_dimensions(1920, 1080, 1920, 1080, false), (1920, 1080));
        assert_eq!(fit_macroblock_dimensions(3840, 2160, 3840, 2160, false), (3840, 2160));
        assert_eq!(fit_macroblock_dimensions(2560, 1600, 1920, 1080, false), (1728, 1080));
        // Arbitrary odd window size
        let (w, h) = fit_macroblock_dimensions(1365, 769, 1920, 1080, false);
        assert_eq!(w % 16, 0);
        assert_eq!(h % 8, 0);
        assert!(w <= 1920 && h <= 1080);
    }

    #[test]
    fn bgra_to_nv12_converts_black_white_and_primary_colors_accurately() {
        let w = 4usize;
        let h = 4usize;

        // Solid black (B=0, G=0, R=0, A=255) -> Y=16, U=128, V=128
        let mut black = vec![0u8; w * h * 4];
        for px in black.chunks_exact_mut(4) {
            px[3] = 255;
        }
        let nv12_black = bgra_to_nv12(&black, w, h, w * 4);
        assert_eq!(nv12_black.len(), w * h * 3 / 2);
        assert!(nv12_black[..w * h].iter().all(|&y| y == 16));
        assert!(nv12_black[w * h..].iter().all(|&uv| uv == 128));

        // Solid white (B=255, G=255, R=255, A=255) -> Y=235, U=128, V=128
        let white = vec![255u8; w * h * 4];
        let nv12_white = bgra_to_nv12(&white, w, h, w * 4);
        assert!(nv12_white[..w * h].iter().all(|&y| (234..=235).contains(&y)));
        assert!(nv12_white[w * h..].iter().all(|&uv| (127..=129).contains(&uv)));

        // Solid red (B=0, G=0, R=255, A=255) -> V should be high (~240), U low (~102)
        let mut red = vec![0u8; w * h * 4];
        for px in red.chunks_exact_mut(4) {
            px[2] = 255;
            px[3] = 255;
        }
        let nv12_red = bgra_to_nv12(&red, w, h, w * 4);
        let u = nv12_red[w * h];
        let v = nv12_red[w * h + 1];
        assert!(v > 220, "expected high Cr/V for red, got {v}");
        assert!(u < 115, "expected low Cb/U for red, got {u}");
    }

    #[test]
    fn scale_bgra_bilinear_preserves_solid_color() {
        let mut src = vec![0u8; 8 * 6 * 4];
        for px in src.chunks_exact_mut(4) {
            px.copy_from_slice(&[0x33, 0x66, 0x99, 0xFF]);
        }
        let scaled = scale_bgra_bilinear(&src, 8, 6, 8 * 4, 4, 4);
        assert_eq!(scaled.len(), 4 * 4 * 4);
        for px in scaled.chunks_exact(4) {
            assert_eq!(px, &[0x33, 0x66, 0x99, 0xFF]);
        }
    }

    #[test]
    fn converts_hvcc_length_prefixed_and_handles_param_set_only_buffer() {
        let mut hvcc = Vec::new();
        let vps = [0x40u8, 0x01, 0x0C, 0x01];
        let sps = [0x42u8, 0x01, 0x01, 0x60];
        let pps = [0x44u8, 0x01, 0xC1, 0x73];
        for nal in [&vps[..], &sps[..], &pps[..]] {
            hvcc.extend_from_slice(&(nal.len() as u32).to_be_bytes());
            hvcc.extend_from_slice(nal);
        }

        let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H265);
        // Param-set-only access unit updates cache and emits standalone CODEC_CONFIG
        let csd_only = splitter.process_length_prefixed(&hvcc, 4, false).unwrap();
        assert_eq!(csd_only.len(), 1);
        assert!(csd_only[0].is_codec_config && !csd_only[0].is_keyframe);
        assert!(splitter.build_cached_csd_frame().is_some());

        // Subsequent IDR without inline VPS/SPS/PPS automatically gets cached CSD prepended
        let mut idr_hvcc = Vec::new();
        let idr = [0x26u8, 0x01, 0xAF, 0x01];
        idr_hvcc.extend_from_slice(&(idr.len() as u32).to_be_bytes());
        idr_hvcc.extend_from_slice(&idr);
        let frames = splitter.process_length_prefixed(&idr_hvcc, 4, false).unwrap();
        assert_eq!(frames.len(), 2);
        assert!(frames[0].is_codec_config);
        assert!(frames[1].is_keyframe);
    }

    #[test]
    fn parallel_4k_matches_serial_with_padding_and_uneven_half_height() {
        let (width,height,stride)=(3840,2002,3840*4+32);
        let mut src=vec![0u8;stride*height];
        for (y,row) in src.chunks_mut(stride).enumerate() {
            for (x,v) in row.iter_mut().enumerate() { *v=(x*7+y*31) as u8; }
        }
        let mut expected=vec![0u8;width*height*3/2];
        let (y,uv)=expected.split_at_mut(width*height);
        convert_rows(&src,width,height,stride,y,uv);
        let mut out=vec![255;expected.len()];
        bgra_to_nv12_into(&src,width,height,stride,&mut out);
        assert!(out==expected);
    }

    #[test]
    fn bgra_to_nv12_handles_padded_d3d11_row_pitch_stride() {
        let w = 4usize;
        let h = 4usize;
        let stride = 32usize; // 16 bytes pixels + 16 bytes GPU alignment padding
        let mut bgra = vec![0xAAu8; stride * h];
        for y in 0..h {
            for x in 0..w {
                let p = y * stride + x * 4;
                // Solid green (B=0, G=255, R=0, A=255)
                bgra[p] = 0;
                bgra[p + 1] = 255;
                bgra[p + 2] = 0;
                bgra[p + 3] = 255;
            }
        }
        let nv12 = bgra_to_nv12(&bgra, w, h, stride);
        assert_eq!(nv12.len(), w * h * 3 / 2);
        // BT.709 green -> Y ≈ 173, U ≈ 41, V ≈ 26
        assert!(nv12[..w * h].iter().all(|&y| (170..=176).contains(&y)));
        assert!(nv12[w * h..].chunks_exact(2).all(|uv| uv[0] < 60 && uv[1] < 45));
    }

    #[test]
    fn rejects_invalid_length_prefix_and_handles_zero_dimensions() {
        assert!(length_prefixed_to_annexb(&[0, 0, 0, 10, 0x65], 4).is_err());
        assert!(length_prefixed_to_annexb(&[0x01], 0).is_err());
        assert_eq!(ensure_even_dimensions(1, 1), (2, 2));
        assert_eq!(fit_even_dimensions(0, 0, 1921, 1081, false), (1920, 1080));
    }
}
