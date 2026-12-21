#ifndef QUICKSCREEN_CORE_H
#define QUICKSCREEN_CORE_H

#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define QS_DEFAULT_CONTROL_PORT 9870
#define QS_DEFAULT_MEDIA_UDP_PORT 9871
#define QS_MEDIA_HEADER_LEN 16
#define QS_MAX_MEDIA_PAYLOAD 1200

/* Status codes */
#define QS_OK 0
#define QS_ERR_NULL_ARG -1
#define QS_ERR_INVALID_UTF8 -2
#define QS_ERR_BUFFER_TOO_SMALL -3
#define QS_ERR_INVALID_INPUT -4
#define QS_ERR_CHECKSUM_MISMATCH -5
#define QS_ERR_AUTH_FAILED -6
#define QS_ERR_REJECTED -7
#define QS_ERR_IO -8
#define QS_ERR_TIMEOUT -9
#define QS_ERR_PIN_REQUIRED -10
#define QS_ERR_INVALID_PIN -11
#define QS_ERR_BUSY_LOCKED -12
#define QS_ERR_TLS_UNTRUSTED -13
#define QS_ERR_CLOSED -14

#ifdef __ANDROID__
/* Decode a raw 352-frame RAOP ALAC packet to interleaved stereo PCM16.
 * Returns bytes written or a negative QS_ERR_* code. */
#define QS_RAOP_PCM_BYTES (352 * 2 * 2)
int32_t qs_raop_decode_alac(const uint8_t *packet, size_t packet_len,
                            uint8_t *pcm, size_t pcm_capacity);
#endif

/* Preemption policies */
#define QS_PREEMPT_LAST_WINS 0
#define QS_PREEMPT_FIRST_LOCKED 1

/* Transport modes */
#define QS_TRANSPORT_UDP 1
#define QS_TRANSPORT_TCP_FALLBACK 2

/* Packet types */
#define QS_PKT_VIDEO 1
#define QS_PKT_AUDIO 2
#define QS_PKT_NACK 3
#define QS_PKT_PROBE 4

typedef struct QsPacketizer QsPacketizer;
typedef struct QsAssembler QsAssembler;
typedef struct QsReceiverHandle QsReceiverHandle;
typedef struct QsSenderHandle QsSenderHandle;

typedef struct QsByteBuffer {
    uint8_t *data;
    size_t len;
} QsByteBuffer;

typedef struct QsPacketBatch {
    QsByteBuffer *packets;
    size_t count;
} QsPacketBatch;

typedef struct QsMediaFrame {
    uint8_t pkt_type;
    uint8_t is_keyframe;
    uint8_t is_codec_config;
    uint8_t _reserved;
    uint32_t frame_id;
    uint32_t pts_ms;
    uint8_t *data;
    size_t data_len;
} QsMediaFrame;

typedef struct QsAssembleResult {
    uint8_t has_frame;
    uint8_t request_force_idr;
    uint16_t nack_count;
    uint16_t nack_seqs[16];
    QsMediaFrame frame;
} QsAssembleResult;

typedef struct QsSenderConnectParams {
    const char *host_ip;
    uint16_t tcp_port;
    uint16_t _pad0;
    const char *client_id;
    const char *client_name;
    const char *desired_mode;                 /* "mirror" | "extend" | "app_window" */
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    uint8_t audio_enabled;
    uint8_t force_tcp_fallback;
    uint16_t _pad1;
    const char *supported_codecs_csv;         /* e.g. "h265,h264" or NULL for default */
    const char *pin_or_null;
    const char *expected_cert_sha256_or_null; /* 64-char hex TOFU pin or NULL */
    uint32_t connect_timeout_ms;              /* 0 => default 5000ms */
} QsSenderConnectParams;

typedef struct QsConnectResult {
    int32_t status;
    uint32_t transport_mode;
    uint16_t udp_media_port;
    uint16_t _pad0;
    uint32_t initial_bitrate_kbps;
    uint32_t grace_period_sec;
    char selected_codec[32];
    char session_id[64];
    char session_token[128];
    char challenge_nonce[64];
    char current_caster[128];
    char server_cert_sha256[80];
} QsConnectResult;

/* Memory management */
void qs_bytes_free(uint8_t *ptr, size_t len);
void qs_packet_batch_free(QsPacketBatch batch);

/* 1. Quick-Connect Code & Target Parser */
int32_t qs_quick_code_encode(
    const char *ipv4_str,
    uint16_t port,
    char *out_buf,
    size_t out_buf_len
);
int32_t qs_quick_code_decode(
    const char *code_str,
    char *out_ip_buf,
    size_t out_ip_buf_len,
    uint16_t *out_port
);
int32_t qs_parse_connect_target(
    const char *input_str,
    char *out_ip_buf,
    size_t out_ip_buf_len,
    uint16_t *out_port
);

/* 2. PIN HMAC-SHA256 Auth */
int32_t qs_compute_pin_hmac(
    const char *nonce,
    const char *pin,
    char *out_hex_buf,
    size_t out_hex_buf_len
);
int32_t qs_verify_pin_hmac(
    const char *nonce,
    const char *expected_pin,
    const char *provided_hmac_hex
);

/* 3. Media Packetizer & FrameAssembler (thread-safe) */
QsPacketizer *qs_packetizer_new(void);
void qs_packetizer_free(QsPacketizer *packetizer);
int32_t qs_packetizer_packetize_video(
    QsPacketizer *packetizer,
    uint32_t frame_id,
    uint32_t pts_ms,
    uint8_t is_keyframe,
    uint8_t is_codec_config,
    const uint8_t *payload,
    size_t payload_len,
    QsPacketBatch *out_batch
);
int32_t qs_packetizer_packetize_audio(
    QsPacketizer *packetizer,
    uint32_t frame_id,
    uint32_t pts_ms,
    const uint8_t *payload,
    size_t payload_len,
    QsPacketBatch *out_batch
);
int32_t qs_packetizer_get_retransmit(
    QsPacketizer *packetizer,
    uint16_t seq_num,
    QsByteBuffer *out_packet
);

QsAssembler *qs_assembler_new(void);
void qs_assembler_free(QsAssembler *assembler);
int32_t qs_assembler_push_packet(
    QsAssembler *assembler,
    const uint8_t *packet,
    size_t packet_len,
    QsAssembleResult *out_result
);

/* 4. Loopback / LAN ReceiverServer & SenderClient Handles (registry-backed, race-free) */
QsReceiverHandle *qs_receiver_start(
    const char *bind_ip,
    uint16_t tcp_port,
    uint16_t udp_port,
    const char *pin_or_null,
    uint8_t preemption_policy,
    uint16_t *out_tcp_port,
    uint16_t *out_udp_port
);
QsReceiverHandle *qs_receiver_start_with_tls(
    const char *bind_ip,
    uint16_t tcp_port,
    uint16_t udp_port,
    const char *pin_or_null,
    uint8_t preemption_policy,
    const char *cert_pem_path_or_null,
    const char *key_pem_path_or_null,
    uint16_t *out_tcp_port,
    uint16_t *out_udp_port
);
int32_t qs_receiver_get_cert_sha256(
    QsReceiverHandle *handle,
    char *out_buf,
    size_t buf_len
);
/* Opt-in preflight. Poll returns bytes, 0 waiting, -1 inactive, -2 too small, -3 drain decoder (run_id set). */
int32_t qs_receiver_set_diagnostic_id(QsReceiverHandle *handle, const char *device_id);
int32_t qs_receiver_attach_diagnostic_decoder(QsReceiverHandle *handle);
int32_t qs_receiver_enable_diagnostics(QsReceiverHandle *handle, int32_t enabled);
int32_t qs_receiver_poll_diagnostic_frame(QsReceiverHandle *handle, uint64_t *run_id, uint8_t *out, size_t capacity);
int32_t qs_receiver_report_diagnostic_decode(QsReceiverHandle *handle, uint64_t run_id, uint32_t decoded_frames, uint64_t decode_total_us, int32_t hardware);
/* Frames are an optional series of big endian u32 lengths and Annex-B access units. */
int32_t qs_quality_run(const char *request, const uint8_t *frames, size_t length, uint64_t encoder_elapsed_us, char *out, size_t capacity);

/* Display JSON is private to the authenticated Direct control stream.
 * The getter returns 1 for a snapshot, 0 when unsupported, or a negative error. */
int32_t qs_receiver_set_display_state(QsReceiverHandle *handle, const char *state_json);
int32_t qs_sender_display_state_json(QsSenderHandle *handle, char *out_json_buf, size_t buf_len);
int32_t qs_sender_select_display(QsSenderHandle *handle, const char *id);

int32_t qs_receiver_get_stats_json(
    QsReceiverHandle *handle,
    char *out_json_buf,
    size_t buf_len
);
int32_t qs_receiver_poll_event(
    QsReceiverHandle *handle,
    uint32_t timeout_ms,
    char *out_json_buf,
    size_t buf_len
);
int32_t qs_receiver_poll_video_frame(
    QsReceiverHandle *handle,
    uint32_t timeout_ms,
    QsMediaFrame *out_frame
);
int32_t qs_receiver_poll_audio_frame(
    QsReceiverHandle *handle,
    uint32_t timeout_ms,
    QsMediaFrame *out_frame
);
int32_t qs_receiver_update_policy(
    QsReceiverHandle *handle,
    const char *pin_or_null,
    uint8_t preemption_policy
);
int32_t qs_receiver_set_supported_codecs(
    QsReceiverHandle *handle,
    const char *codecs_csv
);
int32_t qs_receiver_set_external_busy(
    QsReceiverHandle *handle,
    const char *caster_name_or_null
);
int32_t qs_receiver_preempt_active(
    QsReceiverHandle *handle,
    const char *by_client_name
);
int32_t qs_receiver_force_disconnect(QsReceiverHandle *handle);
int32_t qs_receiver_update_decoder_sample(QsReceiverHandle *handle, const char *session_id, const char *json);
int32_t qs_receiver_request_keyframe(QsReceiverHandle *handle);
void qs_receiver_stop(QsReceiverHandle *handle);

QsSenderHandle *qs_sender_connect_ex(
    const QsSenderConnectParams *params,
    QsConnectResult *out_result
);
QsSenderHandle *qs_sender_connect(
    const char *host_ip,
    uint16_t tcp_port,
    const char *client_name,
    const char *pin_or_null,
    uint8_t force_tcp_fallback,
    uint32_t *out_transport_mode
);
int32_t qs_sender_poll_event(
    QsSenderHandle *handle,
    uint32_t timeout_ms,
    char *out_json_buf,
    size_t buf_len
);
int32_t qs_sender_send_video(
    QsSenderHandle *handle,
    uint32_t frame_id,
    uint32_t pts_ms,
    uint8_t is_keyframe,
    uint8_t is_codec_config,
    const uint8_t *data,
    size_t data_len
);
/* encoder: 0 = unknown, 1 = hardware, 2 = software. */
int32_t qs_sender_send_video_with_encoder(
    QsSenderHandle *handle,
    uint32_t frame_id,
    uint32_t pts_ms,
    uint8_t is_keyframe,
    uint8_t is_codec_config,
    uint8_t encoder,
    const uint8_t *data,
    size_t data_len
);
typedef struct {
    uint32_t width, height, fps, codec;
    uint64_t prepare_us, encode_us, queue_us, queue_drops;
    uint32_t cached;
} QsFrameTiming;
typedef struct {
    uint32_t fps, reduced, bitrate_kbps, burst_bytes, gop_frames;
    uint32_t automatic, samples, late, fast, slow_windows, fast_windows, oversized, penalty;
} QsVideoPolicy;
bool qs_video_refresh_due(uint32_t distance, uint32_t interval);
uint32_t qs_video_min_qp(QsVideoPolicy state);
QsVideoPolicy qs_video_policy_step_with_rate(QsVideoPolicy state, uint32_t requested_fps,
    uint32_t bitrate_kbps, uint8_t above_hd, uint8_t automatic, uint64_t work_us,
    uint32_t keyframe_bytes, uint32_t fixed_fps);
QsVideoPolicy qs_video_policy_step(QsVideoPolicy state, uint32_t requested_fps,
    uint32_t bitrate_kbps, uint8_t above_hd, uint8_t automatic, uint64_t work_us,
    uint32_t keyframe_bytes);

int32_t qs_sender_send_video_timed(
    QsSenderHandle *handle,
    uint32_t frame_id,
    uint32_t pts_ms,
    uint8_t is_keyframe,
    uint8_t is_codec_config,
    uint8_t encoder,
    QsFrameTiming timing,
    const uint8_t *data,
    size_t data_len
);
typedef struct {
    uint32_t width, height, fps, codec;
    uint64_t prepare_us, encode_us, queue_us, queue_drops;
    uint32_t cached;
    uint64_t capture_us, readback_us, scale_us, convert_us, pipeline_wait_us;
    uint32_t target_kbps, burst_bytes;
    uint64_t pipeline_skips;
} QsFrameProfile;
int32_t qs_sender_send_video_profiled(
    QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
    uint8_t is_keyframe, uint8_t is_codec_config, uint8_t encoder,
    QsFrameProfile timing, const uint8_t *data, size_t data_len
);
typedef struct {
    QsFrameProfile base;
    uint32_t gop_frames, min_qp, controls_requested, controls_accepted, controls_verified;
} QsFrameProfileV2;
int32_t qs_sender_send_video_profiled_v2(
    QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
    uint8_t is_keyframe, uint8_t is_codec_config, uint8_t encoder,
    QsFrameProfileV2 timing, const uint8_t *data, size_t data_len
);
int32_t qs_sender_send_video_profiled_v3(
    QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
    uint8_t is_keyframe, uint8_t is_codec_config, uint8_t encoder,
    QsFrameProfileV2 timing, uint32_t refresh_request, const uint8_t *data, size_t data_len
);
int32_t qs_sender_send_video_profiled_v4(
    QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
    uint8_t is_keyframe, uint8_t is_codec_config, uint8_t encoder,
    QsFrameProfileV2 timing, uint32_t refresh_request, uint32_t fixed_fps,
    uint64_t scheduler_late_us, uint64_t replaced_inputs,
    const uint8_t *data, size_t data_len
);
int32_t qs_sender_send_audio(
    QsSenderHandle *handle,
    uint32_t frame_id,
    uint32_t pts_ms,
    const uint8_t *data,
    size_t data_len
);
int32_t qs_sender_switch_mode(
    QsSenderHandle *handle,
    const char *mode,
    uint32_t width,
    uint32_t height,
    uint32_t fps
);
/* Notify the receiver on encoder changes. Use smooth/hd/original, abr/cbr/vbr.
 * Unknown fields are "unknown" or 0. Older receivers ignore the extension. */
int32_t qs_sender_set_video_profile(QsSenderHandle *handle, const char *quality,
                                    const char *bitrate_mode, uint32_t target_kbps, uint32_t fps);

/* Direct Opus profile in Hz: 16000, 24000 (default), 32000 equivalent, 48000.
 * Capture and decoded PCM interfaces remain 48000 Hz stereo S16LE. */
int32_t qs_sender_set_audio_quality(QsSenderHandle *handle, uint32_t sample_rate);
int32_t qs_sender_set_audio(QsSenderHandle *handle, uint8_t enabled);
int32_t qs_sender_ping(QsSenderHandle *handle, uint64_t *out_rtt_us);
int32_t qs_sender_get_session_credentials(
    QsSenderHandle *handle,
    char *out_session_id,
    size_t session_id_len,
    char *out_session_token,
    size_t session_token_len
);
QsSenderHandle *qs_sender_resume_ex(
    const char *host_ip,
    uint16_t tcp_port,
    const char *session_id,
    const char *session_token,
    uint8_t force_tcp_fallback,
    const char *expected_cert_sha256_or_null,
    uint32_t connect_timeout_ms,
    QsConnectResult *out_result
);
QsSenderHandle *qs_sender_resume(
    const char *host_ip,
    uint16_t tcp_port,
    const char *session_id,
    const char *session_token,
    uint8_t force_tcp_fallback,
    uint32_t *out_transport_mode
);
void qs_sender_drop_abruptly(QsSenderHandle *handle);
void qs_sender_disconnect(QsSenderHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* QUICKSCREEN_CORE_H */
