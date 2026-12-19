//! Android RAOP uses raw ALAC packets, without a container or a system decoder.
use crate::ffi::{QS_ERR_BUFFER_TOO_SMALL, QS_ERR_INVALID_INPUT, QS_ERR_NULL_ARG};
use std::cell::RefCell;
use std::panic::catch_unwind;
use symphonia_codec_alac::AlacDecoder;
use symphonia_core::codecs::audio::well_known::CODEC_ID_ALAC;
use symphonia_core::codecs::audio::{AudioCodecParameters, AudioDecoder};
use symphonia_core::packet::PacketRef;
use symphonia_core::units::{Duration, Timestamp};

// ALACSpecificConfig for the AirPlay audio profile: 352 frames, 16-bit stereo, 44.1 kHz.
const CONFIG: [u8; 24] = [
    0, 0, 1, 0x60, 0, 16, 40, 10, 14, 2, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xac, 0x44,
];
const PCM_BYTES: usize = 352 * 2 * 2;

fn decoder() -> Option<AlacDecoder> {
    let mut params = AudioCodecParameters::new();
    params
        .for_codec(CODEC_ID_ALAC)
        .with_extra_data(Box::new(CONFIG));
    AlacDecoder::try_new(&params, &Default::default()).ok()
}

// The RTP worker lives for one stream. Reuse its sample buffers without a global lock.
thread_local! {
    static DECODER: RefCell<Option<AlacDecoder>> = RefCell::new(decoder());
}

fn decode(input: &[u8], pcm: &mut [u8]) -> i32 {
    DECODER.with(|slot| {
        let mut slot = slot.borrow_mut();
        let Some(dec) = slot.as_mut() else {
            return QS_ERR_INVALID_INPUT;
        };
        let packet = PacketRef::new(0, Timestamp::ZERO, Duration::ZERO, input);
        let Ok(audio) = dec.decode_ref(&packet) else {
            return QS_ERR_INVALID_INPUT;
        };
        let bytes = audio.samples_interleaved() * 2;
        if bytes == 0 || bytes > pcm.len() {
            return QS_ERR_INVALID_INPUT;
        }
        audio.copy_bytes_interleaved_as::<i16, _>(&mut pcm[..bytes]);
        bytes as i32
    })
}

/// Decode a single RAOP audio payload. Invalid packets are dropped by the caller.
///
/// # Safety
/// The input and output regions must be valid, non-overlapping and live for the call.
#[no_mangle]
pub unsafe extern "C" fn qs_raop_decode_alac(
    packet: *const u8,
    packet_len: usize,
    pcm: *mut u8,
    pcm_capacity: usize,
) -> i32 {
    if packet.is_null() || pcm.is_null() {
        return QS_ERR_NULL_ARG;
    }
    if !(3..=32768).contains(&packet_len) {
        return QS_ERR_INVALID_INPUT;
    }
    if pcm_capacity < PCM_BYTES {
        return QS_ERR_BUFFER_TOO_SMALL;
    }
    let input = unsafe { std::slice::from_raw_parts(packet, packet_len) };
    // No decoder panic may cross the C ABI boundary.
    catch_unwind(|| {
        let out = unsafe { std::slice::from_raw_parts_mut(pcm, PCM_BYTES) };
        decode(input, out)
    })
    .unwrap_or(QS_ERR_INVALID_INPUT)
}

#[cfg(test)]
mod tests {
    use super::*;

    // FFmpeg ALAC encoder, stereo ramps, explicit sample count removed for a full RAOP frame.
    const RAMP: &str = "20000000000d080187fe6600a1fff40d0c016dfe5e0135ff38005fffedff06df8542a2a2a000000000000000000000000000000000000000000000000000000000000000000001ff0107ff85dc03c1e0f0783c1e000000000000000000000000000000000000000000000000000000000000000000000000000000ff8080f0";
    const SHORT: &str = "2000100000010000000d0c0161fe72012bff3a0063ffe80d0c0161fe72012bff3a0063ffe8088888bfe00f20ef7bd5400000007fc01878";

    fn run(input: &[u8], out: &mut [u8]) -> i32 {
        unsafe { qs_raop_decode_alac(input.as_ptr(), input.len(), out.as_mut_ptr(), out.len()) }
    }

    #[test]
    fn raop_packet_decodes_to_exact_stereo_samples_after_bad_packet() {
        let input = hex::decode(RAMP).unwrap();
        let mut pcm = [0; PCM_BYTES];
        assert_eq!(run(&input, &mut pcm[..16]), QS_ERR_BUFFER_TOO_SMALL);
        assert_eq!(run(&input[..8], &mut pcm), QS_ERR_INVALID_INPUT);
        assert_eq!(run(&input, &mut pcm), PCM_BYTES as i32);
        for (i, pair) in pcm.as_chunks::<4>().0.iter().enumerate() {
            let i = i as i16;
            assert_eq!(i16::from_le_bytes([pair[0], pair[1]]), 10 * i - 1760);
            assert_eq!(i16::from_le_bytes([pair[2], pair[3]]), 3000 - 15 * i);
        }
    }

    #[test]
    fn partial_packet_does_not_emit_previous_samples() {
        let mut pcm = [0; PCM_BYTES];
        assert_eq!(run(&hex::decode(RAMP).unwrap(), &mut pcm), PCM_BYTES as i32);
        assert_eq!(run(&hex::decode(SHORT).unwrap(), &mut pcm), 128 * 4);
        for (i, pair) in pcm[..512].as_chunks::<4>().0.iter().enumerate() {
            let i = i as i16;
            assert_eq!(i16::from_le_bytes([pair[0], pair[1]]), i);
            assert_eq!(i16::from_le_bytes([pair[2], pair[3]]), i * 2);
        }
    }
}
