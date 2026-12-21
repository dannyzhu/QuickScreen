//! Native Windows Media Foundation (`IMFTransform` + `ICodecAPI`) H.264 / HEVC encoder.
//!
//! Prioritizes hardware MFTs (`MFT_ENUM_FLAG_HARDWARE`: NVENC / AMD AMF / Intel QuickSync)
//! and automatically falls back to strictly synchronous software MFTs (`CMSH264EncoderMFT`)
//! both at creation time and at runtime if a hardware or asynchronous MFT fails `ProcessInput` /
//! `ProcessOutput` or produces 0 frames after initial inputs.
//!
//! Key reliability guarantees for Windows 10/11, ARM64 Prism emulation & VM environments:
//! - Properly drives `IMFMediaEventGenerator` (`METransformNeedInput` / `METransformHaveOutput`)
//!   whenever an asynchronous MFT (`MF_TRANSFORM_ASYNC != 0`) is unlocked.
//! - Configures both `MF_LOW_LATENCY = 1` on MFT attributes AND `CODECAPI_AVLowLatencyMode = true`
//!   + `0` B-frames **before** `SetOutputType` (required by `CMSH264EncoderMFT` to disable
//!   multi-frame lookahead buffering).
//! - Inspects `GetInputStreamInfo(0).cbSize` and `MF_MT_DEFAULT_STRIDE` so NV12 buffers always
//!   satisfy the MFT's exact row stride and 16-macroblock slice height padding.
//! - Seeds out-of-band `MF_MT_MPEG_SEQUENCE_HEADER` CSD and falls back to AVCC/HVCC length-prefixed
//!   NAL parsing if an MFT does not emit Annex-B start codes.

use std::io::Write;
use std::time::{Duration, Instant};

use quickscreen_win_kit::{CaptureBackendError, EncodedVideoFrame, VideoCodec};
use windows::core::{Interface, GUID};
use windows::Win32::Media::MediaFoundation::{
    eAVEncCommonRateControlMode_CBR, CODECAPI_AVEncCommonBufferSize,
    CODECAPI_AVEncCommonMeanBitRate, CODECAPI_AVEncCommonRateControlMode,
    CODECAPI_AVEncCommonQualityVsSpeed, CODECAPI_AVEncVideoMinQP,
    CODECAPI_AVEncMPVDefaultBPictureCount, CODECAPI_AVEncMPVGOPSize,
    CODECAPI_AVEncNumWorkerThreads, CODECAPI_AVEncVideoForceKeyFrame, CODECAPI_AVLowLatencyMode,
    ICodecAPI, IMFActivate, IMFMediaEventGenerator, IMFSample, IMFTransform, METransformHaveOutput,
    METransformNeedInput, MFCreateMediaType, MFCreateMemoryBuffer, MFCreateSample,
    MFMediaType_Video, MFShutdown, MFStartup, MFTEnumEx, MFVideoFormat_H264, MFVideoFormat_HEVC,
    MFVideoFormat_NV12, MFVideoInterlace_Progressive, MFSTARTUP_NOSOCKET,
    MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG, MFT_ENUM_FLAG_HARDWARE, MFT_ENUM_FLAG_SORTANDFILTER,
    MFT_ENUM_FLAG_SYNCMFT, MFT_INPUT_STREAM_INFO, MFT_MESSAGE_COMMAND_FLUSH,
    MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, MFT_MESSAGE_NOTIFY_END_OF_STREAM,
    MFT_MESSAGE_NOTIFY_END_STREAMING, MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_OUTPUT_DATA_BUFFER,
    MFT_OUTPUT_STREAM_PROVIDES_SAMPLES, MFT_REGISTER_TYPE_INFO, MF_EVENT_FLAG_NO_WAIT,
    MF_E_NO_EVENTS_AVAILABLE, MF_E_TRANSFORM_NEED_MORE_INPUT, MF_E_TRANSFORM_STREAM_CHANGE,
    MF_MT_AVG_BITRATE, MF_MT_DEFAULT_STRIDE, MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE,
    MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE, MF_MT_MPEG2_PROFILE, MF_MT_MPEG_SEQUENCE_HEADER,
    MF_MT_PIXEL_ASPECT_RATIO, MF_MT_SUBTYPE, MF_TRANSFORM_ASYNC, MF_TRANSFORM_ASYNC_UNLOCK,
    MF_VERSION,
};
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_INPROC_SERVER};
use windows::Win32::System::Variant::VARIANT;

use crate::nal_annexb::{ensure_macroblock_dimensions, AnnexBCodec, AnnexBStreamSplitter};

/// `MFSampleExtension_CleanPoint` GUID (`9cdf01d8-a0f0-43ba-b077-eaa06cbd728a`).
const MF_SAMPLE_EXTENSION_CLEAN_POINT: GUID =
    GUID::from_u128(0x9cdf01d8_a0f0_43ba_b077_eaa06cbd728a);

/// `MF_LOW_LATENCY` MFT attribute GUID (`9c27891a-ed7a-40e1-88e8-b22727a024ee`).
const MF_LOW_LATENCY_ATTR: GUID = GUID::from_u128(0x9c27891a_ed7a_40e1_88e8_b22727a024ee);

/// `CLSID_CMSH264EncoderMFT` (`6ca50344-051a-4ded-9779-a43305165e35`) — inbox Windows software H.264 MFT.
const CLSID_CMSH264_ENCODER_MFT: GUID = GUID::from_u128(0x6ca50344_051a_4ded_9779_a43305165e35);

/// `eAVEncH264VProfile_Base` (66) / `eAVEncH264VProfile_Main` (77).
const H264_PROFILE_BASE: u32 = 66;
const H264_PROFILE_MAIN: u32 = 77;

#[derive(Default)]
struct Controls {
    plan: Option<(u32, u32, u32)>,
    requested: u32,
    accepted: u32,
    verified: u32,
    workers_requested: u32,
}

impl Controls {
    // Keep readback independent of setter success. Some MFTs accept a property
    // only before streaming and later reject even a write of the same value.
    fn set(&mut self, api: &ICodecAPI, bit: u32, key: &GUID, value: u32) {
        self.requested |= bit;
        unsafe {
            if api.SetValue(key, &VARIANT::from(value)).is_ok() {
                self.accepted |= bit;
            }
            if api.GetValue(key).ok().and_then(|v| u32::try_from(&v).ok()) == Some(value) {
                self.verified |= bit;
            }
        }
    }
}

fn workers() -> u32 {
    std::thread::available_parallelism().map_or(1, |n| {
        // Reserve a lane for acquisition. Larger guests may use more slices.
        n.get().saturating_sub(1).clamp(1, 12) as u32
    })
}

/// Low-latency Windows Media Foundation H.264 / H.265 encoder.
pub struct MfVideoEncoder {
    transform: IMFTransform,
    codec_api: Option<ICodecAPI>,
    controls: Controls,
    event_gen: Option<IMFMediaEventGenerator>,
    codec: VideoCodec,
    width: u32,
    height: u32,
    fps: u32,
    sample_fps: u32,
    current_bitrate_kbps: u32,
    input_stride: usize,
    input_aligned_height: usize,
    input_min_cb_size: usize,
    provides_output_samples: bool,
    output_buffer_size: u32,
    splitter: AnnexBStreamSplitter,
    frame_counter: u32,
    inputs_fed: u32,
    need_input_credits: u32,
    have_output_credits: u32,
    is_hardware: bool,
    is_async: bool,
    mf_started: bool,
}

impl MfVideoEncoder {
    // Probe the actual NV12 path. A listed hardware MFT can still reject input
    // or stall on a virtual adapter. Never invoke the normal software fallback here.
    pub fn probe_hardware_hevc(width: u32, height: u32, fps: u32) -> bool {
        let (w, h) = ensure_macroblock_dimensions(width, height);
        let fps = fps.clamp(1, 120);
        if w > 8192 || h > 8192 || unsafe { MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET) }.is_err() {
            return false;
        }
        let Ok(mut enc) = Self::try_create_with_flags(
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            true,
            true,
            w,
            h,
            fps,
            VideoCodec::H265,
            12_000,
        ) else {
            unsafe {
                let _ = MFShutdown();
            }
            return false;
        };
        let nv12 = vec![128; w as usize * h as usize * 3 / 2];
        for i in 0..5 {
            match enc.encode_nv12_inner(&nv12, i * 1000 / fps) {
                Ok(frames) if frames.iter().any(|f| !f.is_codec_config) => return true,
                Err(_) => return false,
                _ => {}
            }
        }
        false
    }

    /// Creates and configures a Media Foundation encoder for `(width, height, fps, codec)`.
    /// Attempts hardware MFTs first (`MFT_ENUM_FLAG_HARDWARE`), falling back to strictly
    /// synchronous software MFTs (`MFT_ENUM_FLAG_SYNCMFT` / `CMSH264EncoderMFT`).
    pub fn new(
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        bitrate_kbps: u32,
    ) -> Result<Self, CaptureBackendError> {
        let (safe_w, safe_h) = ensure_macroblock_dimensions(width, height);
        let safe_fps = fps.clamp(1, 120);
        let safe_bitrate = bitrate_kbps.max(500);

        unsafe {
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET).map_err(|e| {
                CaptureBackendError::EncoderUnavailable(format!("MFStartup failed: {e}"))
            })?;
        }

        // Pass 1: Hardware MFTs (NVENC / AMF / QuickSync), async or sync.
        match Self::try_create_with_flags(
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            true,
            true,
            safe_w,
            safe_h,
            safe_fps,
            codec,
            safe_bitrate,
        ) {
            Ok(enc) => return Ok(enc),
            Err(hw_err) => {
                append_encoder_log(&format!(
                    "Hardware MFT unavailable ({hw_err}); falling back to sync software MFT"
                ));
            }
        }

        // Pass 2: Strictly synchronous software MFTs (never unlocked Async MFTs without fallback).
        match Self::try_create_software_sync_already_started(
            safe_w,
            safe_h,
            safe_fps.min(30),
            codec,
            safe_bitrate.min(if safe_w.max(safe_h) > 1920 {
                24000
            } else {
                14000
            }),
        ) {
            Ok(enc) => Ok(enc),
            Err(sw_err) => {
                unsafe {
                    let _ = MFShutdown();
                }
                Err(CaptureBackendError::EncoderUnavailable(sw_err))
            }
        }
    }

    /// Creates a strictly synchronous software Media Foundation encoder (skipping hardware & async MFTs).
    pub fn new_software_sync(
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        bitrate_kbps: u32,
    ) -> Result<Self, CaptureBackendError> {
        let (safe_w, safe_h) = ensure_macroblock_dimensions(width, height);
        let safe_fps = fps.clamp(1, 120);
        let safe_bitrate = bitrate_kbps.max(500);

        unsafe {
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET).map_err(|e| {
                CaptureBackendError::EncoderUnavailable(format!("MFStartup failed: {e}"))
            })?;
        }

        match Self::try_create_software_sync_already_started(
            safe_w,
            safe_h,
            safe_fps.min(30),
            codec,
            safe_bitrate.min(if safe_w.max(safe_h) > 1920 {
                24000
            } else {
                14000
            }),
        ) {
            Ok(enc) => Ok(enc),
            Err(err) => {
                unsafe {
                    let _ = MFShutdown();
                }
                Err(CaptureBackendError::EncoderUnavailable(err))
            }
        }
    }

    fn try_create_software_sync_already_started(
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        bitrate_kbps: u32,
    ) -> Result<Self, String> {
        let mut last_err = match Self::try_create_with_flags(
            MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
            false,
            false,
            width,
            height,
            fps,
            codec,
            bitrate_kbps,
        ) {
            Ok(enc) => return Ok(enc),
            Err(e) => e,
        };

        // Direct fallback to inbox Microsoft Software H.264 Encoder MFT (`CMSH264EncoderMFT`).
        if codec == VideoCodec::H264 {
            let direct_res = unsafe {
                CoCreateInstance::<_, IMFTransform>(
                    &CLSID_CMSH264_ENCODER_MFT,
                    None,
                    CLSCTX_INPROC_SERVER,
                )
            };
            match direct_res {
                Ok(transform) => {
                    match Self::configure_transform(
                        transform,
                        false,
                        false,
                        width,
                        height,
                        fps,
                        codec,
                        bitrate_kbps,
                    ) {
                        Ok(enc) => return Ok(enc),
                        Err(e) => {
                            last_err = format!(
                                "CLSID_CMSH264EncoderMFT configure failed: {e} (prev: {last_err})"
                            );
                        }
                    }
                }
                Err(e) => {
                    last_err = format!(
                        "CoCreateInstance(CMSH264EncoderMFT) failed: {e} (prev: {last_err})"
                    );
                }
            }
        }

        Err(last_err)
    }

    #[allow(clippy::too_many_arguments)]
    fn try_create_with_flags(
        flags: MFT_ENUM_FLAG,
        is_hardware: bool,
        allow_async: bool,
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        bitrate_kbps: u32,
    ) -> Result<Self, String> {
        let output_subtype = match codec {
            VideoCodec::H264 => MFVideoFormat_H264,
            VideoCodec::H265 => MFVideoFormat_HEVC,
        };

        let input_info = MFT_REGISTER_TYPE_INFO {
            guidMajorType: MFMediaType_Video,
            guidSubtype: MFVideoFormat_NV12,
        };
        let output_info = MFT_REGISTER_TYPE_INFO {
            guidMajorType: MFMediaType_Video,
            guidSubtype: output_subtype,
        };

        let mut activates_ptr: *mut Option<IMFActivate> = std::ptr::null_mut();
        let mut count: u32 = 0;

        unsafe {
            MFTEnumEx(
                MFT_CATEGORY_VIDEO_ENCODER,
                flags,
                Some(&input_info),
                Some(&output_info),
                &mut activates_ptr,
                &mut count,
            )
            .map_err(|e| format!("MFTEnumEx failed: {e}"))?;
        }

        if count == 0 || activates_ptr.is_null() {
            return Err(format!(
                "no {} MFT registered for {:?}",
                if is_hardware {
                    "hardware"
                } else {
                    "sync software"
                },
                codec
            ));
        }

        let activates = unsafe { std::slice::from_raw_parts(activates_ptr, count as usize) };
        let mut last_err = String::from("failed to activate MFT");
        let mut created: Option<Self> = None;

        for act_opt in activates {
            let Some(act) = act_opt else { continue };
            let activated = unsafe { act.ActivateObject::<IMFTransform>() };
            match activated {
                Ok(transform) => match Self::configure_transform(
                    transform,
                    is_hardware,
                    allow_async,
                    width,
                    height,
                    fps,
                    codec,
                    bitrate_kbps,
                ) {
                    Ok(enc) => {
                        created = Some(enc);
                        break;
                    }
                    Err(e) => {
                        last_err = e;
                    }
                },
                Err(e) => {
                    last_err = format!("ActivateObject failed: {e}");
                }
            }
        }

        unsafe {
            // Release remaining IMFActivate pointers and free the COM array
            for i in 0..count as usize {
                std::ptr::drop_in_place(activates_ptr.add(i));
            }
            CoTaskMemFree(Some(activates_ptr as *const core::ffi::c_void));
        }

        created.ok_or(last_err)
    }

    #[allow(clippy::too_many_arguments)]
    fn configure_transform(
        transform: IMFTransform,
        is_hardware: bool,
        allow_async: bool,
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        bitrate_kbps: u32,
    ) -> Result<Self, String> {
        unsafe {
            let mut is_async = false;
            if let Ok(attrs) = transform.GetAttributes() {
                if attrs.GetUINT32(&MF_TRANSFORM_ASYNC).unwrap_or(0) != 0 {
                    if !allow_async {
                        return Err("skipped async MFT during sync-only enumeration".to_string());
                    }
                    attrs
                        .SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)
                        .map_err(|e| format!("MF_TRANSFORM_ASYNC_UNLOCK failed: {e}"))?;
                    is_async = true;
                }
                // Request low-latency zero-reordering mode via MFT attributes prior to SetOutputType.
                let _ = attrs.SetUINT32(&MF_LOW_LATENCY_ATTR, 1);
            }

            let event_gen = if is_async {
                Some(
                    transform
                        .cast::<IMFMediaEventGenerator>()
                        .map_err(|e| format!("async MFT missing IMFMediaEventGenerator: {e}"))?,
                )
            } else {
                None
            };

            // CRITICAL for CMSH264EncoderMFT: enable LowLatencyMode + 0 B-frames BEFORE SetOutputType
            // so the encoder does not allocate a multi-frame lookahead buffer queue.
            let codec_api = transform.cast::<ICodecAPI>().ok();
            if let Some(api) = &codec_api {
                let low_latency = VARIANT::from(true);
                let _ = api.SetValue(&CODECAPI_AVLowLatencyMode, &low_latency);

                let zero_b_frames = VARIANT::from(0u32);
                let _ = api.SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &zero_b_frames);

                let gop_size =
                    VARIANT::from(fps.saturating_mul(if width.max(height) > 1920 || width.min(height) > 1080 { if is_hardware { 4 } else { 12 } } else { 2 }));
                let _ = api.SetValue(&CODECAPI_AVEncMPVGOPSize, &gop_size);

                let mean_bps = VARIANT::from(bitrate_kbps.saturating_mul(1000));
                let _ = api.SetValue(&CODECAPI_AVEncCommonMeanBitRate, &mean_bps);
            }

            if !is_hardware {
                if let Some(api) = &codec_api {
                    let _ = api.SetValue(&CODECAPI_AVEncNumWorkerThreads, &VARIANT::from(workers()));
                    if codec == VideoCodec::H264 && (width.max(height) > 1920 || width.min(height) > 1080) {
                        let _ = api.SetValue(&CODECAPI_AVEncCommonQualityVsSpeed, &VARIANT::from(33u32));
                    }
                    if codec == VideoCodec::H264 {
                        // The H.264 HRD buffer is specified in bytes. Treat the
                        // request as a hint: some MFTs ignore optional controls.
                        let _ = api.SetValue(
                            &CODECAPI_AVEncCommonRateControlMode,
                            &VARIANT::from(eAVEncCommonRateControlMode_CBR.0 as u32),
                        );
                        let buffer = quickscreen_win_kit::burst_budget(bitrate_kbps);
                        let _ =
                            api.SetValue(&CODECAPI_AVEncCommonBufferSize, &VARIANT::from(buffer));
                    }
                }
            }

            let output_subtype = match codec {
                VideoCodec::H264 => MFVideoFormat_H264,
                VideoCodec::H265 => MFVideoFormat_HEVC,
            };

            // Configure output media type FIRST (required by MF video encoders).
            // For H.264 prefer Baseline -> Main -> default profile for zero-B-frame instant first frame.
            let profiles: &[Option<u32>] = match codec {
                VideoCodec::H264 => &[Some(H264_PROFILE_BASE), Some(H264_PROFILE_MAIN), None],
                VideoCodec::H265 => &[None],
            };
            let mut out_set_err = String::from("SetOutputType failed");
            let mut out_set_ok = false;
            for &profile in profiles {
                let out_type =
                    MFCreateMediaType().map_err(|e| format!("MFCreateMediaType: {e}"))?;
                out_type
                    .SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)
                    .map_err(|e| format!("set output major type: {e}"))?;
                out_type
                    .SetGUID(&MF_MT_SUBTYPE, &output_subtype)
                    .map_err(|e| format!("set output subtype: {e}"))?;
                out_type
                    .SetUINT32(&MF_MT_AVG_BITRATE, bitrate_kbps.saturating_mul(1000))
                    .map_err(|e| format!("set avg bitrate: {e}"))?;
                out_type
                    .SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)
                    .map_err(|e| format!("set interlace mode: {e}"))?;
                out_type
                    .SetUINT64(&MF_MT_FRAME_SIZE, pack_u32_pair(width, height))
                    .map_err(|e| format!("set output frame size: {e}"))?;
                out_type
                    .SetUINT64(&MF_MT_FRAME_RATE, pack_u32_pair(fps, 1))
                    .map_err(|e| format!("set output frame rate: {e}"))?;
                out_type
                    .SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u32_pair(1, 1))
                    .map_err(|e| format!("set output PAR: {e}"))?;
                if let Some(p) = profile {
                    let _ = out_type.SetUINT32(&MF_MT_MPEG2_PROFILE, p);
                }

                match transform.SetOutputType(0, &out_type, 0) {
                    Ok(()) => {
                        out_set_ok = true;
                        break;
                    }
                    Err(e) => {
                        out_set_err = format!("SetOutputType(profile={profile:?}) failed: {e}");
                    }
                }
            }
            if !out_set_ok {
                return Err(out_set_err);
            }

            // Configure NV12 input media type (try without forcing MF_MT_DEFAULT_STRIDE first,
            // then retry with MF_MT_DEFAULT_STRIDE = width if the MFT requires it).
            let in_type = MFCreateMediaType().map_err(|e| format!("MFCreateMediaType(in): {e}"))?;
            in_type
                .SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)
                .map_err(|e| format!("set input major type: {e}"))?;
            in_type
                .SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)
                .map_err(|e| format!("set input subtype: {e}"))?;
            in_type
                .SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)
                .map_err(|e| format!("set input interlace: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_FRAME_SIZE, pack_u32_pair(width, height))
                .map_err(|e| format!("set input frame size: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_FRAME_RATE, pack_u32_pair(fps, 1))
                .map_err(|e| format!("set input frame rate: {e}"))?;
            in_type
                .SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack_u32_pair(1, 1))
                .map_err(|e| format!("set input PAR: {e}"))?;

            if let Err(first_in_err) = transform.SetInputType(0, &in_type, 0) {
                let _ = in_type.SetUINT32(&MF_MT_DEFAULT_STRIDE, width);
                transform.SetInputType(0, &in_type, 0).map_err(|e| {
                    format!("SetInputType(NV12) failed: {e} (without stride: {first_in_err})")
                })?;
            }

            // Re-apply low-latency tuning after SetInputType for hardware MFTs that read ICodecAPI post-negotiation.
            if let Some(api) = &codec_api {
                let low_latency = VARIANT::from(true);
                let _ = api.SetValue(&CODECAPI_AVLowLatencyMode, &low_latency);

                let zero_b_frames = VARIANT::from(0u32);
                let _ = api.SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &zero_b_frames);

                let gop_size =
                    VARIANT::from(fps.saturating_mul(if width.max(height) > 1920 || width.min(height) > 1080 { if is_hardware { 4 } else { 12 } } else { 2 }));
                let _ = api.SetValue(&CODECAPI_AVEncMPVGOPSize, &gop_size);

                let mean_bps = VARIANT::from(bitrate_kbps.saturating_mul(1000));
                let _ = api.SetValue(&CODECAPI_AVEncCommonMeanBitRate, &mean_bps);
            }

            // Resolve the MFT's exact NV12 input stride and minimum cbSize requirements.
            let mut in_stream_info = MFT_INPUT_STREAM_INFO::default();
            let input_min_cb_size = if transform.GetInputStreamInfo(0, &mut in_stream_info).is_ok()
            {
                in_stream_info.cbSize as usize
            } else {
                0
            };
            let default_stride = transform
                .GetInputCurrentType(0)
                .ok()
                .and_then(|mt| mt.GetUINT32(&MF_MT_DEFAULT_STRIDE).ok())
                .map(|raw| (raw as i32).unsigned_abs() as usize)
                .filter(|&s| s >= width as usize)
                .unwrap_or(width as usize);

            let (input_stride, input_aligned_height) = resolve_nv12_input_layout(
                width as usize,
                height as usize,
                default_stride,
                input_min_cb_size,
            );

            let out_stream_info = transform
                .GetOutputStreamInfo(0)
                .map_err(|e| format!("GetOutputStreamInfo: {e}"))?;
            let provides_output_samples =
                (out_stream_info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32)) != 0;
            let output_buffer_size = out_stream_info.cbSize.max(width * height);

            let _ = transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
            let _ = transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);

            let mut enc = Self {
                transform,
                codec_api,
                event_gen,
                controls: Controls::default(),
                codec,
                width,
                height,
                fps,
                sample_fps: fps,
                current_bitrate_kbps: bitrate_kbps,
                input_stride,
                input_aligned_height,
                input_min_cb_size,
                provides_output_samples,
                output_buffer_size,
                splitter: AnnexBStreamSplitter::new(AnnexBCodec::from(codec)),
                frame_counter: 0,
                inputs_fed: 0,
                need_input_credits: 0,
                have_output_credits: 0,
                is_hardware,
                is_async,
                mf_started: true,
            };
            if enc.is_async {
                enc.poll_async_events();
            }
            enc.seed_sequence_header_from_output_type();
            Ok(enc)
        }
    }

    pub fn bitrate_kbps(&self) -> u32 {
        self.current_bitrate_kbps
    }

    pub fn video_rate_readback(&self) -> Option<quickscreen_win_kit::VideoRateReadback> {
        use windows::Win32::Media::MediaFoundation::{
            eAVEncCommonRateControlMode_GlobalLowDelayVBR, eAVEncCommonRateControlMode_GlobalVBR,
            eAVEncCommonRateControlMode_LowDelayVBR, eAVEncCommonRateControlMode_PeakConstrainedVBR,
            eAVEncCommonRateControlMode_UnconstrainedVBR,
        };
        let api = self.codec_api.as_ref()?;
        let read = |key: &GUID| unsafe {
            api.GetValue(key).ok().and_then(|v| u32::try_from(&v).ok())
        };
        let bitrate_mode = read(&CODECAPI_AVEncCommonRateControlMode).map(|value| {
            if value == eAVEncCommonRateControlMode_CBR.0 as u32 {
                "cbr"
            } else if [
                eAVEncCommonRateControlMode_PeakConstrainedVBR,
                eAVEncCommonRateControlMode_UnconstrainedVBR,
                eAVEncCommonRateControlMode_LowDelayVBR,
                eAVEncCommonRateControlMode_GlobalVBR,
                eAVEncCommonRateControlMode_GlobalLowDelayVBR,
            ].iter().any(|mode| mode.0 as u32 == value) {
                "vbr"
            } else {
                "unknown"
            }
        });
        let target_kbps = read(&CODECAPI_AVEncCommonMeanBitRate)
            .map(|bps| bps / 1000).filter(|kbps| (1..=1_000_000).contains(kbps));
        Some(quickscreen_win_kit::VideoRateReadback { bitrate_mode, target_kbps })
    }

    pub fn set_sample_fps(&mut self, fps: u32) {
        self.sample_fps = fps.max(1);
    }

    pub fn fps(&self) -> u32 {
        self.fps
    }

    pub fn dimensions(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    pub fn is_hardware(&self) -> bool {
        self.is_hardware
    }

    pub fn is_async(&self) -> bool {
        self.is_async
    }

    pub fn input_layout_summary(&self) -> String {
        format!(
            "hw={} async={} stride={} aligned_h={} cbSize={}",
            self.is_hardware,
            self.is_async,
            self.input_stride,
            self.input_aligned_height,
            self.input_min_cb_size
        )
    }

    pub fn apply_software_controls(&mut self, timing: &mut quickscreen_win_kit::FrameTiming) {
        let Some(api) = &self.codec_api else { return };
        // Do not repeat a full property negotiation on every pacing change.
        let ceiling = if self.width.max(self.height) > 1920 || self.width.min(self.height) > 1080 {
            self.fps.max(30).saturating_mul(12)
        } else { timing.gop_frames };
        let plan = (self.current_bitrate_kbps, ceiling, timing.min_qp);
        if self.controls.plan != Some(plan) {
            let mut status = Controls { plan: Some(plan), ..Default::default() };
            if self.codec == VideoCodec::H264 {
                status.set(api, 64, &CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR.0 as u32);
                status.set(api, 2, &CODECAPI_AVEncCommonBufferSize, timing.burst_bytes);
                status.set(api, 8, &CODECAPI_AVEncVideoMinQP, timing.min_qp);
                if self.width.max(self.height) > 1920 || self.width.min(self.height) > 1080 {
                    status.set(api, 16, &CODECAPI_AVEncCommonQualityVsSpeed, 33);
                }
            }
            status.set(api, 1, &CODECAPI_AVEncCommonMeanBitRate, self.current_bitrate_kbps.saturating_mul(1000));
            if timing.gop_frames != 0 {
                // Some MFTs only latch this ceiling at negotiation. Shorter
                // adaptive intervals are driven by actual picture feedback.
                status.set(api, 4, &CODECAPI_AVEncMPVGOPSize, ceiling);
            }
            status.workers_requested = workers();
            status.set(api, 128, &CODECAPI_AVEncNumWorkerThreads, status.workers_requested);
            self.controls = status;
        }
        timing.encoder_workers_requested = self.controls.workers_requested;
        timing.controls_requested = self.controls.requested;
        timing.controls_accepted = self.controls.accepted;
        timing.controls_verified = self.controls.verified;
    }

    /// Updates target bitrate dynamically while streaming.
    pub fn update_bitrate(&mut self, bitrate_kbps: u32) {
        let clamped = bitrate_kbps.max(500);
        self.current_bitrate_kbps = clamped;
        if let Some(api) = &self.codec_api {
            let bps = VARIANT::from(clamped.saturating_mul(1000));
            unsafe {
                let _ = api.SetValue(&CODECAPI_AVEncCommonMeanBitRate, &bps);
                if !self.is_hardware && self.codec == VideoCodec::H264 {
                    let buffer = quickscreen_win_kit::burst_budget(clamped);
                    let _ = api.SetValue(&CODECAPI_AVEncCommonBufferSize, &VARIANT::from(buffer));
                }
            }
        }
    }

    /// Requests an immediate IDR keyframe from the MFT (`CODECAPI_AVEncVideoForceKeyFrame = 1`).
    pub fn request_key_frame(&self) {
        if let Some(api) = &self.codec_api {
            let force = VARIANT::from(1u32);
            unsafe {
                let _ = api.SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &force);
            }
        }
    }

    /// Encodes one tightly packed NV12 frame (`width * height * 3 / 2` bytes) and returns any emitted
    /// split `CODEC_CONFIG` + `IDR`/P-frame [`EncodedVideoFrame`]s.
    ///
    /// If a hardware or asynchronous MFT fails `ProcessInput`/`ProcessOutput` or produces 0 encoded
    /// frames after 5 fed inputs, automatically switches in-place to the synchronous software MFT
    /// (`CMSH264EncoderMFT`) and encodes the frame immediately.
    pub fn encode_nv12(
        &mut self,
        nv12: &[u8],
        pts_ms: u32,
    ) -> Result<Vec<EncodedVideoFrame>, CaptureBackendError> {
        let can_fallback = self.is_hardware || self.is_async;
        self.inputs_fed = self.inputs_fed.saturating_add(1);

        match self.encode_nv12_inner(nv12, pts_ms) {
            Ok(frames) => {
                if can_fallback
                    && frames.is_empty()
                    && self.inputs_fed >= 5
                    && self.frame_counter == 0
                {
                    append_encoder_log(&format!(
                        "MFT ({}) produced 0 frames after {} inputs; switching in-place to sync software MFT",
                        self.input_layout_summary(),
                        self.inputs_fed
                    ));
                    if let Ok(sw) = Self::new_software_sync(
                        self.width,
                        self.height,
                        self.fps,
                        self.codec,
                        self.current_bitrate_kbps,
                    ) {
                        *self = sw;
                        self.request_key_frame();
                        self.inputs_fed = 1;
                        return self.encode_nv12_inner(nv12, pts_ms);
                    }
                }
                Ok(frames)
            }
            Err(err) if can_fallback => {
                append_encoder_log(&format!(
                    "MFT ({}) failed ({err}); switching in-place to sync software MFT",
                    self.input_layout_summary()
                ));
                let sw = Self::new_software_sync(
                    self.width,
                    self.height,
                    self.fps,
                    self.codec,
                    self.current_bitrate_kbps,
                )?;
                *self = sw;
                self.request_key_frame();
                self.inputs_fed = 1;
                self.encode_nv12_inner(nv12, pts_ms)
            }
            Err(err) => Err(err),
        }
    }

    fn poll_async_events(&mut self) {
        let Some(ref gen) = self.event_gen else {
            return;
        };
        for _ in 0..64 {
            match unsafe { gen.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(ev) => {
                    if let Ok(ev_type) = unsafe { ev.GetType() } {
                        if ev_type == METransformNeedInput.0 as u32 {
                            self.need_input_credits = self.need_input_credits.saturating_add(1);
                        } else if ev_type == METransformHaveOutput.0 as u32 {
                            self.have_output_credits = self.have_output_credits.saturating_add(1);
                        }
                    }
                }
                Err(e) if e.code() == MF_E_NO_EVENTS_AVAILABLE => break,
                Err(_) => break,
            }
        }
    }

    fn wait_for_async_need_input(&mut self, timeout: Duration) -> bool {
        if !self.is_async {
            return true;
        }
        let deadline = Instant::now() + timeout;
        loop {
            self.poll_async_events();
            if self.need_input_credits > 0 {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn encode_nv12_inner(
        &mut self,
        nv12: &[u8],
        pts_ms: u32,
    ) -> Result<Vec<EncodedVideoFrame>, CaptureBackendError> {
        let w = self.width as usize;
        let h = self.height as usize;
        let tight_len = w * h * 3 / 2;
        if nv12.len() < tight_len {
            return Err(CaptureBackendError::InitializationFailed(format!(
                "NV12 buffer too small: {} < {}",
                nv12.len(),
                tight_len
            )));
        }

        let plane_len = self.input_stride * self.input_aligned_height * 3 / 2;
        let alloc_len = plane_len.max(self.input_min_cb_size).max(tight_len);

        let mut pre_drained = Vec::new();
        if self.is_async {
            self.poll_async_events();
            if self.have_output_credits > 0 {
                pre_drained.extend(self.drain_outputs(pts_ms)?);
            }
            if !self.wait_for_async_need_input(Duration::from_millis(30)) {
                return Err(CaptureBackendError::EncoderUnavailable(
                    "async MFT did not signal METransformNeedInput within 30ms".to_string(),
                ));
            }
        }

        unsafe {
            let sample = MFCreateSample().map_err(|e| {
                CaptureBackendError::EncoderUnavailable(format!("MFCreateSample: {e}"))
            })?;
            let buffer = MFCreateMemoryBuffer(alloc_len as u32).map_err(|e| {
                CaptureBackendError::EncoderUnavailable(format!("MFCreateMemoryBuffer: {e}"))
            })?;

            let mut dst_ptr: *mut u8 = std::ptr::null_mut();
            buffer
                .Lock(&mut dst_ptr, None, None)
                .map_err(|e| CaptureBackendError::EncoderUnavailable(format!("Lock: {e}")))?;

            let dst = std::slice::from_raw_parts_mut(dst_ptr, alloc_len);
            if self.input_stride == w && self.input_aligned_height == h {
                dst[..tight_len].copy_from_slice(&nv12[..tight_len]);
                if alloc_len > tight_len {
                    dst[tight_len..].fill(128);
                }
            } else {
                // Pack Y plane row-by-row with input_stride and pad extra macroblock rows with Y=16.
                let y_plane_bytes = self.input_stride * self.input_aligned_height;
                dst[..y_plane_bytes].fill(16);
                for row in 0..h {
                    let src_off = row * w;
                    let dst_off = row * self.input_stride;
                    dst[dst_off..dst_off + w].copy_from_slice(&nv12[src_off..src_off + w]);
                }
                // Pack UV plane row-by-row starting at y_plane_bytes and pad extra rows with UV=128.
                dst[y_plane_bytes..].fill(128);
                let src_uv_base = w * h;
                for row in 0..(h / 2) {
                    let src_off = src_uv_base + row * w;
                    let dst_off = y_plane_bytes + row * self.input_stride;
                    if dst_off + w <= alloc_len {
                        dst[dst_off..dst_off + w].copy_from_slice(&nv12[src_off..src_off + w]);
                    }
                }
            }

            let _ = buffer.Unlock();
            buffer
                .SetCurrentLength(alloc_len as u32)
                .map_err(|e| CaptureBackendError::EncoderUnavailable(format!("SetLen: {e}")))?;

            sample
                .AddBuffer(&buffer)
                .map_err(|e| CaptureBackendError::EncoderUnavailable(format!("AddBuffer: {e}")))?;
            let sample_time_100ns = (pts_ms as i64) * 10_000;
            let sample_dur_100ns = 10_000_000i64 / (self.sample_fps as i64);
            let _ = sample.SetSampleTime(sample_time_100ns);
            let _ = sample.SetSampleDuration(sample_dur_100ns);

            if self.is_async {
                self.need_input_credits = self.need_input_credits.saturating_sub(1);
                self.transform.ProcessInput(0, &sample, 0).map_err(|e| {
                    CaptureBackendError::EncoderUnavailable(format!(
                        "async ProcessInput failed (0x{:08X}): {e}",
                        e.code().0 as u32
                    ))
                })?;
                // Give async hardware encoder a brief moment to emit METransformHaveOutput.
                let wait_until = Instant::now() + Duration::from_millis(8);
                while self.have_output_credits == 0 && Instant::now() < wait_until {
                    self.poll_async_events();
                    if self.have_output_credits > 0 {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(1));
                }
            } else if let Err(err) = self.transform.ProcessInput(0, &sample, 0) {
                // Drain output if sync MFT is full, then retry ProcessInput once
                pre_drained.extend(self.drain_outputs(pts_ms)?);
                self.transform.ProcessInput(0, &sample, 0).map_err(|e| {
                    CaptureBackendError::EncoderUnavailable(format!(
                        "ProcessInput failed (alloc={alloc_len}, stride={}, ah={}, first={err}): {e}",
                        self.input_stride, self.input_aligned_height
                    ))
                })?;
            }
        }

        pre_drained.extend(self.drain_outputs(pts_ms)?);
        Ok(pre_drained)
    }

    fn seed_sequence_header_from_output_type(&mut self) {
        unsafe {
            let Ok(out_type) = self.transform.GetOutputCurrentType(0) else {
                return;
            };
            let Ok(blob_len) = out_type.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) else {
                return;
            };
            if blob_len == 0 || blob_len > 65_536 {
                return;
            }
            let mut blob = vec![0u8; blob_len as usize];
            if out_type
                .GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut blob, None)
                .is_ok()
            {
                let parsed = self.splitter.process_annexb(&blob, false);
                if parsed.is_empty() {
                    let _ = self.splitter.process_length_prefixed(&blob, 4, false);
                }
            }
        }
    }

    fn drain_outputs(
        &mut self,
        fallback_pts_ms: u32,
    ) -> Result<Vec<EncodedVideoFrame>, CaptureBackendError> {
        let mut frames = Vec::new();

        loop {
            if self.is_async {
                self.poll_async_events();
                if self.have_output_credits == 0 {
                    break;
                }
                self.have_output_credits = self.have_output_credits.saturating_sub(1);
            }

            let output_sample: Option<IMFSample> = if self.provides_output_samples {
                None
            } else {
                unsafe {
                    let s = MFCreateSample().map_err(|e| {
                        CaptureBackendError::EncoderUnavailable(format!("MFCreateSample(out): {e}"))
                    })?;
                    let b = MFCreateMemoryBuffer(self.output_buffer_size).map_err(|e| {
                        CaptureBackendError::EncoderUnavailable(format!(
                            "MFCreateMemoryBuffer(out): {e}"
                        ))
                    })?;
                    let _ = s.AddBuffer(&b);
                    Some(s)
                }
            };

            let mut out_buf = MFT_OUTPUT_DATA_BUFFER {
                dwStreamID: 0,
                pSample: std::mem::ManuallyDrop::new(output_sample),
                dwStatus: 0,
                pEvents: std::mem::ManuallyDrop::new(None),
            };
            let mut status: u32 = 0;

            let hr_res = unsafe {
                self.transform
                    .ProcessOutput(0, std::slice::from_mut(&mut out_buf), &mut status)
            };

            let sample_opt = unsafe { std::mem::ManuallyDrop::take(&mut out_buf.pSample) };
            let _events_opt = unsafe { std::mem::ManuallyDrop::take(&mut out_buf.pEvents) };

            match hr_res {
                Ok(()) => {
                    if let Some(sample) = sample_opt {
                        self.extract_frames_from_sample(&sample, fallback_pts_ms, &mut frames);
                    }
                }
                Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => {
                    break;
                }
                Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                    // Re-negotiate updated output media type if the MFT changed stream format
                    unsafe {
                        if let Ok(new_type) = self.transform.GetOutputAvailableType(0, 0) {
                            let _ = self.transform.SetOutputType(0, &new_type, 0);
                        }
                    }
                    self.seed_sequence_header_from_output_type();
                    continue;
                }
                Err(e) => {
                    return Err(CaptureBackendError::EncoderUnavailable(format!(
                        "ProcessOutput failed (0x{:08X}): {e}",
                        e.code().0 as u32
                    )));
                }
            }
        }

        Ok(frames)
    }

    fn extract_frames_from_sample(
        &mut self,
        sample: &IMFSample,
        fallback_pts_ms: u32,
        out: &mut Vec<EncodedVideoFrame>,
    ) {
        unsafe {
            let Ok(buf) = sample.ConvertToContiguousBuffer() else {
                return;
            };

            let mut ptr: *mut u8 = std::ptr::null_mut();
            let mut current_len: u32 = 0;
            if buf.Lock(&mut ptr, None, Some(&mut current_len)).is_err() {
                return;
            }
            let bytes = if !ptr.is_null() && current_len > 0 {
                std::slice::from_raw_parts(ptr, current_len as usize).to_vec()
            } else {
                Vec::new()
            };
            let _ = buf.Unlock();

            if bytes.is_empty() {
                return;
            }

            let pts_ms = sample
                .GetSampleTime()
                .map(|t100ns| (t100ns.max(0) / 10_000) as u32)
                .unwrap_or(fallback_pts_ms);
            let clean_point = sample
                .GetUINT32(&MF_SAMPLE_EXTENSION_CLEAN_POINT)
                .unwrap_or(0)
                != 0;

            let mut splits = self.splitter.process_annexb(&bytes, clean_point);
            if splits.is_empty() {
                if let Ok(lp) = self
                    .splitter
                    .process_length_prefixed(&bytes, 4, clean_point)
                {
                    splits = lp;
                }
            }

            for split in splits {
                let id = self.frame_counter;
                self.frame_counter = self.frame_counter.wrapping_add(1);
                out.push(EncodedVideoFrame {
                    frame_id: id,
                    pts_ms,
                    is_keyframe: split.is_keyframe,
                    is_codec_config: split.is_codec_config,
                    encoder: if self.is_hardware() {
                        quickscreen_win_kit::EncoderKind::Hardware
                    } else {
                        quickscreen_win_kit::EncoderKind::Software
                    },
                    codec: self.codec,
                    timing: Default::default(),
                    encoded_at: None,
                    annex_b_data: split.annexb_data,
                });
            }
        }
    }
}

impl Drop for MfVideoEncoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            if self.mf_started {
                let _ = MFShutdown();
            }
        }
    }
}

fn resolve_nv12_input_layout(
    width: usize,
    height: usize,
    default_stride: usize,
    min_cb_size: usize,
) -> (usize, usize) {
    let stride = default_stride.max(width);
    let tight = stride * height * 3 / 2;
    if min_cb_size <= tight {
        return (stride, height);
    }
    let aligned_h = ((height + 15) / 16) * 16;
    if stride * aligned_h * 3 / 2 >= min_cb_size {
        return (stride, aligned_h);
    }
    let aligned_w = ((stride + 15) / 16) * 16;
    if aligned_w * aligned_h * 3 / 2 >= min_cb_size {
        return (aligned_w, aligned_h);
    }
    let needed_h = ((min_cb_size * 2 + stride * 3 - 1) / (stride * 3)).max(height);
    let even_h = (needed_h + 1) & !1;
    (stride, even_h)
}

fn pack_u32_pair(hi: u32, lo: u32) -> u64 {
    ((hi as u64) << 32) | (lo as u64)
}

fn append_encoder_log(msg: &str) {
    let path = std::env::temp_dir().join("quickscreen-capture.log");
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "[QuickScreen MF] {msg}");
    }
}
