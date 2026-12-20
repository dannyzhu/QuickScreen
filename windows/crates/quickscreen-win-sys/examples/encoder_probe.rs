//! Offline MFT check for Windows guests. Uses generated NV12 planes only.
//! cargo run --release --example encoder_probe
#[cfg(not(windows))]
fn main() {
    eprintln!("Requires Windows Media Foundation.");
}

#[cfg(windows)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    use windows::Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED};
    unsafe { RoInitialize(RO_INIT_MULTITHREADED)? };
    let result = measure();
    unsafe { RoUninitialize() };
    result
}

#[cfg(windows)]
fn measure() -> Result<(), Box<dyn std::error::Error>> {
    use quickscreen_win_kit::{
        qs_video_min_qp, qs_video_policy_step, FrameTiming, VideoCodec, VideoPolicy,
    };
    use quickscreen_win_sys::win::MfVideoEncoder;
    use std::time::Instant;
    const W: usize = 3840;
    const H: usize = 2160;
    let mut nv12 = vec![128u8; W * H * 3 / 2];
    let mut seed = 1u32;
    for row in nv12[..W * H].chunks_exact_mut(W) {
        for block in row.chunks_exact_mut(8) {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            block.fill(16 + ((seed >> 24) % 220) as u8);
        }
    }
    let mut mft =
        MfVideoEncoder::new_software_sync(W as u32, H as u32, 24, VideoCodec::H264, 24000)?;
    let mut plan = qs_video_policy_step(VideoPolicy::default(), 24, 24000, 1, 0, 0, 0);
    println!("4K H264 software, synthetic NV12, fixed 24 fps input timestamps, startup + recovery at 24, then adaptive GOP");
    let mut timings = vec![];
    let mut keys = 0;
    let mut pictures = 0;
    let mut distance = 0u32;
    for i in 0..1020u32 {
        let mut timing = FrameTiming {
            gop_frames: plan.gop_frames,
            min_qp: qs_video_min_qp(plan),
            burst_bytes: plan.burst_bytes,
            ..Default::default()
        };
        if mft.bitrate_kbps() != plan.bitrate_kbps {
            mft.update_bitrate(plan.bitrate_kbps);
        }
        mft.apply_software_controls(&mut timing);
        let reason = match i {
            0 => "startup",
            24 => "recovery",
            _ if quickscreen_win_kit::qs_video_refresh_due(distance, plan.gop_frames) => "periodic",
            _ => "none",
        };
        if reason != "none" {
            mft.request_key_frame();
        }
        for y in 100..400 {
            let off = y * W + 24 * (i as usize % 144);
            nv12[off..off + 240].fill(40 + (i % 140) as u8);
        }
        let start = Instant::now();
        let encoded = mft.encode_nv12(&nv12, i * 1000 / 24)?;
        timings.push(start.elapsed().as_micros());
        for frame in encoded.iter().filter(|f| !f.is_codec_config) {
            pictures += 1;
            distance = if frame.is_keyframe { 1 } else { distance + 1 };
            if frame.is_keyframe {
                keys += 1;
                let size = frame.annex_b_data.len() as u32;
                println!("input={i} request={reason} workers={} idr_bytes={size} kbps={} budget={} min_qp={} gop={} requested={} accepted={} verified={}",
                    timing.encoder_workers_requested,plan.bitrate_kbps,plan.burst_bytes,timing.min_qp,plan.gop_frames,
                    timing.controls_requested,timing.controls_accepted,timing.controls_verified);
                plan = qs_video_policy_step(plan, 24, 24000, 1, 0, 0, size);
            }
        }
    }
    timings.sort_unstable();
    println!(
        "pictures={pictures} keyframes={keys} encode_call_median_us={} p95_us={}",
        timings[timings.len() / 2],
        timings[(timings.len() * 95 - 1) / 100]
    );
    if pictures < 1016 || keys < 4 {
        return Err("Insufficient encoder output".into());
    }
    Ok(())
}
