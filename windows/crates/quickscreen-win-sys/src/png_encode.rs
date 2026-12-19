//! Minimal zero-dependency pure-Rust PNG encoder and `data:image/png;base64,...` helper.
//!
//! Used to encode 320x180 window thumbnails and app icons from BGRA/RGBA pixel buffers
//! cleanly on both Windows (`PrintWindow` / `SHGetFileInfoW`) and non-Windows host previews.

use base64::Engine as _;

const PNG_SIGNATURE: [u8; 8] = [137, 80, 78, 71, 13, 10, 26, 10];

/// Encodes tightly packed RGBA8 pixels into a valid PNG byte stream using stored zlib blocks.
pub fn encode_rgba_png(rgba: &[u8], width: u32, height: u32) -> Vec<u8> {
    let w = width as usize;
    let h = height as usize;
    assert_eq!(
        rgba.len(),
        w * h * 4,
        "RGBA buffer size mismatch: expected {}, got {}",
        w * h * 4,
        rgba.len()
    );

    // Build raw filtered scanlines: 1 filter byte (0 = None) + w*4 RGBA bytes per row.
    let row_len = 1 + w * 4;
    let mut raw = Vec::with_capacity(row_len * h);
    for y in 0..h {
        raw.push(0u8); // Filter type 0 (None)
        let off = y * w * 4;
        raw.extend_from_slice(&rgba[off..off + w * 4]);
    }

    let zlib_data = zlib_store(&raw);

    let mut out = Vec::with_capacity(64 + zlib_data.len());
    out.extend_from_slice(&PNG_SIGNATURE);

    // IHDR: width(4), height(4), bit_depth(8), color_type(6=RGBA), comp(0), filter(0), interlace(0)
    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&height.to_be_bytes());
    ihdr[8] = 8;
    ihdr[9] = 6;
    write_chunk(&mut out, b"IHDR", &ihdr);
    write_chunk(&mut out, b"IDAT", &zlib_data);
    write_chunk(&mut out, b"IEND", &[]);
    out
}

/// Encodes BGRA8 pixels (optionally top-down or bottom-up) into a `data:image/png;base64,...` URL.
pub fn bgra_to_png_data_url(
    bgra: &[u8],
    width: u32,
    height: u32,
    stride: usize,
    flip_vertical: bool,
) -> String {
    let w = width as usize;
    let h = height as usize;
    let mut rgba = vec![0u8; w * h * 4];
    for y in 0..h {
        let src_y = if flip_vertical { h - 1 - y } else { y };
        let src_row = src_y * stride;
        let dst_row = y * w * 4;
        for x in 0..w {
            let s = src_row + x * 4;
            let d = dst_row + x * 4;
            if s + 3 < bgra.len() {
                rgba[d] = bgra[s + 2];
                rgba[d + 1] = bgra[s + 1];
                rgba[d + 2] = bgra[s];
                rgba[d + 3] = bgra[s + 3];
            }
        }
    }
    rgba_to_png_data_url(&rgba, width, height)
}

/// Encodes RGBA8 pixels into a `data:image/png;base64,...` data URL.
pub fn rgba_to_png_data_url(rgba: &[u8], width: u32, height: u32) -> String {
    let png = encode_rgba_png(rgba, width, height);
    let b64 = base64::engine::general_purpose::STANDARD.encode(&png);
    format!("data:image/png;base64,{b64}")
}

/// Generates a clean gradient placeholder thumbnail PNG data URL (used by host previews).
pub fn solid_badge_png_data_url(width: u32, height: u32, rgb_top: [u8; 3], rgb_bottom: [u8; 3]) -> String {
    let w = width as usize;
    let h = height as usize;
    let mut rgba = vec![0u8; w * h * 4];
    for y in 0..h {
        let t = if h > 1 {
            y as f32 / (h - 1) as f32
        } else {
            0.0
        };
        let r = (rgb_top[0] as f32 * (1.0 - t) + rgb_bottom[0] as f32 * t).round() as u8;
        let g = (rgb_top[1] as f32 * (1.0 - t) + rgb_bottom[1] as f32 * t).round() as u8;
        let b = (rgb_top[2] as f32 * (1.0 - t) + rgb_bottom[2] as f32 * t).round() as u8;
        for x in 0..w {
            let i = (y * w + x) * 4;
            rgba[i] = r;
            rgba[i + 1] = g;
            rgba[i + 2] = b;
            rgba[i + 3] = 255;
        }
    }
    rgba_to_png_data_url(&rgba, width, height)
}

fn write_chunk(out: &mut Vec<u8>, chunk_type: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(chunk_type);
    out.extend_from_slice(data);
    let mut crc = crc32_update(0xFFFF_FFFF, chunk_type);
    crc = crc32_update(crc, data);
    out.extend_from_slice(&(!crc).to_be_bytes());
}

fn zlib_store(data: &[u8]) -> Vec<u8> {
    let max_block = 65535usize;
    let num_blocks = data.len().div_ceil(max_block).max(1);
    let mut out = Vec::with_capacity(2 + data.len() + num_blocks * 5 + 4);
    // Zlib header: CMF=0x78 (deflate, 32K window), FLG=0x01 (check bits)
    out.push(0x78);
    out.push(0x01);

    let mut offset = 0usize;
    loop {
        let remaining = data.len().saturating_sub(offset);
        let chunk_len = remaining.min(max_block);
        let is_final = offset + chunk_len >= data.len();
        out.push(if is_final { 0x01 } else { 0x00 });
        let len16 = chunk_len as u16;
        out.extend_from_slice(&len16.to_le_bytes());
        out.extend_from_slice(&(!len16).to_le_bytes());
        out.extend_from_slice(&data[offset..offset + chunk_len]);
        offset += chunk_len;
        if is_final {
            break;
        }
    }

    let adler = adler32(data);
    out.extend_from_slice(&adler.to_be_bytes());
    out
}

fn adler32(data: &[u8]) -> u32 {
    const MOD_ADLER: u32 = 65521;
    let mut s1: u32 = 1;
    let mut s2: u32 = 0;
    for &b in data {
        s1 = (s1 + b as u32) % MOD_ADLER;
        s2 = (s2 + s1) % MOD_ADLER;
    }
    (s2 << 16) | s1
}

fn crc32_update(mut crc: u32, data: &[u8]) -> u32 {
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    crc
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_valid_png_signature_and_data_url() {
        let url = solid_badge_png_data_url(16, 12, [10, 120, 255], [30, 60, 160]);
        assert!(url.starts_with("data:image/png;base64,"));
        let b64 = url.strip_prefix("data:image/png;base64,").unwrap();
        let bytes = base64::engine::general_purpose::STANDARD.decode(b64).unwrap();
        assert_eq!(&bytes[..8], &PNG_SIGNATURE);
        assert_eq!(&bytes[12..16], b"IHDR");
        assert_eq!(u32::from_be_bytes(bytes[16..20].try_into().unwrap()), 16);
        assert_eq!(u32::from_be_bytes(bytes[20..24].try_into().unwrap()), 12);
        assert!(bytes.ends_with(&[0x00, 0x00, 0x00, 0x00, b'I', b'E', b'N', b'D', 0xAE, 0x42, 0x60, 0x82]));
    }
}
