//! Control and network measurements live in the same core as macOS.
use quickscreen_core::quality::run_json;
use std::collections::HashMap;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex, OnceLock,
};

pub(super) fn run(request: &str) -> String {
    static ENCODERS: OnceLock<Mutex<HashMap<u64, Arc<AtomicBool>>>> = OnceLock::new();
    let active = ENCODERS.get_or_init(Default::default);
    let input: serde_json::Value = serde_json::from_str(request).unwrap_or_default();
    let id = input["run_id"].as_u64().unwrap_or_default();
    if input["action"] == "cancel" {
        if let Some(flag) = active.lock().unwrap().get(&id) {
            flag.store(true, Ordering::Release);
        }
    }
    if input["action"] != "full" || id == 0 {
        return run_json(request, &[], 0);
    }
    let flag = Arc::new(AtomicBool::new(false));
    active.lock().unwrap().insert(id, flag.clone());
    let start = std::time::Instant::now();
    #[cfg(windows)]
    let frames = sample(&flag).unwrap_or_default();
    #[cfg(not(windows))]
    let frames = Vec::new();
    let elapsed = start.elapsed().as_micros() as u64;
    let result = if flag.load(Ordering::Acquire) {
        run_json(&format!(r#"{{"action":"cancel","run_id":{id}}}"#), &[], 0)
    } else {
        run_json(request, &frames, elapsed)
    };
    active.lock().unwrap().remove(&id);
    result
}

#[cfg(windows)]
fn sample(cancel: &AtomicBool) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    use quickscreen_win_kit::VideoCodec;
    use quickscreen_win_sys::win::MfVideoEncoder;
    use windows::Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED};
    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe { RoUninitialize() }
        }
    }
    unsafe { RoInitialize(RO_INIT_MULTITHREADED)? }
    let _apartment = Apartment;
    const W: usize = 1280;
    const H: usize = 720;
    let mut mft = MfVideoEncoder::new(W as u32, H as u32, 30, VideoCodec::H264, 4000)?;
    let mut nv12 = vec![128u8; W * H * 3 / 2];
    let mut config = Vec::new();
    let mut frames = Vec::new();
    let mut count = 0;
    for i in 0..60usize {
        if cancel.load(Ordering::Acquire) {
            break;
        }
        if i % 15 == 0 {
            mft.request_key_frame();
        }
        nv12[..W * H].fill(36);
        for y in 220..460 {
            let off = y * W + i * 16;
            nv12[off..off + 240].fill(210);
        }
        for bit in 0..6 {
            if (i >> bit) & 1 == 1 {
                for y in 40..72 {
                    let off = y * W + bit * 48;
                    nv12[off..off + 32].fill(230);
                }
            }
        }
        for frame in mft.encode_nv12(&nv12, i as u32 * 1000 / 30)? {
            if frame.is_codec_config {
                config.clear();
                config.extend_from_slice(&frame.annex_b_data);
                continue;
            }
            if count == 0 && !frame.is_keyframe {
                continue;
            }
            let prefix: &[u8] = if frame.is_keyframe { &config } else { &[] };
            let length = (prefix.len() + frame.annex_b_data.len()) as u32;
            frames.extend_from_slice(&length.to_be_bytes());
            frames.extend_from_slice(prefix);
            frames.extend_from_slice(&frame.annex_b_data);
            count += 1;
        }
    }
    Ok(frames)
}
