// Optional process adapter for the unmodified vendored UxPlay receiver.
// Only our framed events reach the parent; discard all third-party logging.
#include <arpa/inet.h>
#include <dns_sd.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "android_dnssd_shim.h"
#include "raop.h"

static FILE *output;
static void event(char kind, const void *bytes, size_t size) {
    if (size > 16*1024*1024) return;
    uint32_t length = htonl((uint32_t)size);
    flockfile(output);
    fputc(kind, output);
    fwrite(&length, sizeof length, 1, output);
    if (size) fwrite(bytes, 1, size, output);
    if (fflush(output) || ferror(output)) _exit(0);
    funlockfile(output);
}

static DNSServiceRef service[2];
static DNSServiceRef *reference(const char *type) {
    return &service[strcmp(type, "_raop._tcp.") == 0];
}
static int publish(void *context, const char *type, const char *name, uint16_t port,
                   const uint8_t *record, int length) {
    return DNSServiceRegister(reference(type), 0, kDNSServiceInterfaceIndexAny, name, type,
                              "local.", NULL, htons(port), length, record, NULL, NULL);
}
static void unpublish(void *context, const char *type) {
    DNSServiceRef *ref = reference(type);
    if (*ref) DNSServiceRefDeallocate(*ref);
    *ref = NULL;
}
#include <math.h>
#include <pthread.h>
static pthread_mutex_t stateLock = PTHREAD_MUTEX_INITIALIZER;
static playback_info_t playback;
static uintptr_t generation;
static bool playingURL;
void qs_watch_controller(bool localPlaylist);

// A sender may reopen its event socket while changing tracks. Only finish
// playback if this is still the same session after the reconnect window.
static void confirmDisconnect(void *ticket) {
    pthread_mutex_lock(&stateLock);
    if (playingURL && generation == (uintptr_t)ticket) {
        playingURL = false;
        playback = (playback_info_t){0};
        event('E',NULL,0);
    }
    pthread_mutex_unlock(&stateLock);
}
void qs_controller_changed(bool connected) {
    pthread_mutex_lock(&stateLock);
    uintptr_t ticket = ++generation;
    if (!connected && playingURL)
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                         dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),
                         (void *)ticket,confirmDisconnect);
    pthread_mutex_unlock(&stateLock);
}


static void number(char kind, float value) {
    char text[48];
    snprintf(text, sizeof text, "%.9g", value);
    event(kind, text, strlen(text));
}
static void play(void *ctx, const char *location, float start) {
    if (!location) return;
    qs_watch_controller(!strncmp(location, "http://localhost:", 17));
    pthread_mutex_lock(&stateLock);
    generation++;
    playingURL = true;
    // /play requests active playback. Report that intent during loading,
    // as Android's playWhenReady does; only a pause should zero the rate.
    playback = (playback_info_t){.position=start,.rate=1,.playback_buffer_empty=true};
    pthread_mutex_unlock(&stateLock);
    event('U', location, strlen(location));
    if (start > 0) number('S', start);
}
static void rate(void *ctx, float value) {
    if (!isfinite(value) || value < 0) return;
    pthread_mutex_lock(&stateLock);
    if (playingURL) playback.rate = value;
    pthread_mutex_unlock(&stateLock);
    number('T', value);
}
static void scrub(void *ctx, float value) {
    if (!isfinite(value) || value < 0) return;
    pthread_mutex_lock(&stateLock);
    if (playingURL) playback.position = value;
    pthread_mutex_unlock(&stateLock);
    number('S', value);
}
static void end(void *ctx) {
    pthread_mutex_lock(&stateLock);
    generation++;
    playingURL = false;
    playback = (playback_info_t){0};
    pthread_mutex_unlock(&stateLock);
    event('E',NULL,0);
}
static void reset(void *ctx, reset_type_t which) {
    if (which != RESET_TYPE_ON_VIDEO_PLAY && which != RESET_TYPE_RTP_TO_HLS_TEARDOWN) end(ctx);
}
static void connReset(void *ctx, int reason) { end(ctx); }
static void playbackInfo(void *ctx, playback_info_t *info) {
    pthread_mutex_lock(&stateLock);
    *info = playback;
    pthread_mutex_unlock(&stateLock);
}
static float removePlaylist(void *ctx) {
    playback_info_t snapshot;
    playbackInfo(ctx, &snapshot);
    return snapshot.position;
}
static void allProfiles(void *ctx, const char **custom) { *custom = NULL; }
static void ignore(void *ctx) {}
// UxPlay requires a callback even when error logging is intentionally disabled.
static void discardLog(void *ctx, int level, const char *message) {}

#include "mirror_mode.h"

static void command(const char *line) {
    if (!strncmp(line,"D ",2)) {
        if (setMirrorMode(line+2)) event('D',line+2,strcspn(line+2,"\r\n"));
        return;
    }
    double position, duration;
    float rate;
    int ready = 1, buffering = 0;
    int n = sscanf(line,"P %lf %lf %f %d %d",&position,&duration,&rate,&ready,&buffering);
    if ((n != 3 && n != 5) || !isfinite(position) || !isfinite(duration) || !isfinite(rate)) return;
    pthread_mutex_lock(&stateLock);
    if (playingURL) playback = (playback_info_t){
        .duration=duration,.position=position,.rate=rate,.seek_duration=duration,
        .ready_to_play=ready,.playback_buffer_empty=buffering,.playback_likely_to_keep_up=ready && !buffering
    };
    pthread_mutex_unlock(&stateLock);
}

static int setCodec(void *ctx, video_codec_t codec, unsigned short sw, unsigned short sh,
                    unsigned short x, unsigned short y, unsigned short width, unsigned short height) {
    return codec == VIDEO_CODEC_H264 || codec == VIDEO_CODEC_H265 ? 0 : -1;
}

static void video(void *ctx, raop_ntp_t *clock, video_decode_struct *sample) {
    if (!sample || !sample->data || sample->data_len <= 0 || sample->data_len > 16*1024*1024-5) return;
    uint8_t *src = sample->data;
    size_t size = sample->data_len;
    bool key = false;
    for (size_t i=0; i+3<size; i++) {
        if (src[i] || src[i+1] || src[i+2] != 1) continue;
        unsigned nal = src[i+3];
        if (sample->is_h265) {
            unsigned type = (nal >> 1) & 63;
            key = type >= 16 && type <= 21;
        } else {
            key = (nal & 31) == 5;
        }
        if (key) break;
    }
    uint8_t *payload = malloc(size+5);
    if (!payload) return;
    uint32_t time = htonl((uint32_t)(sample->ntp_time_local/1000000));
    memcpy(payload, &time, 4);
    payload[4] = key;
    memcpy(payload+5, src, size);
    event(sample->is_h265 ? 'H' : 'V', payload, size+5);
    free(payload);
}
#include <AudioToolbox/AudioToolbox.h>

// RAOP uses 44.1 kHz stereo. Each RAOP RTP worker owns a separate converter.
static _Thread_local AudioConverterRef converter;
static _Thread_local uint8_t codec;

static void disposeAudio(void *ctx) {
    if (converter) AudioConverterDispose(converter);
    converter = NULL;
    codec = 0;
}
static void audioEnded(void *ctx) {
    disposeAudio(ctx);
    event('B',NULL,0);
}
// RTSP GET /info calls this unconditionally, before any audio packets arrive.
static _Atomic(float) volumeDB = 0;
static double currentVolume(void *ctx) { return volumeDB; }
static void volume(void *ctx, float db) {
    if (!isfinite(db)) return;
    db = fmaxf(-144, fminf(0, db));
    volumeDB = db;
    number('L',db <= -144 ? 0 : powf(10, db / 20));
}
static bool configureAudio(uint8_t type) {
    if (codec == type && converter) return true;
    disposeAudio(NULL);
    static const uint8_t alac[] = {0,0,1,96, 0,16,40,10,14,2,0,255, 0,0,0,0,0,0,0,0, 0,0,172,68};
    static const uint8_t lc[] = {0x12,0x10}, eld[] = {0xf8,0xe8,0x50,0};
    AudioStreamBasicDescription in = {.mChannelsPerFrame=2,.mSampleRate=44100};
    AudioStreamBasicDescription out = {.mFormatID=kAudioFormatLinearPCM,
        .mFormatFlags=kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, .mSampleRate=44100,
        .mChannelsPerFrame=2,.mBytesPerFrame=4,.mBytesPerPacket=4,.mFramesPerPacket=1,.mBitsPerChannel=16};
    const uint8_t *cookie;
    UInt32 size;
    switch (type) {
    case 2:
        in.mFormatID=kAudioFormatAppleLossless;
        in.mFormatFlags=kAppleLosslessFormatFlag_16BitSourceData;
        in.mFramesPerPacket=352;
        cookie=alac;
        size=sizeof alac;
        break;
    case 4:
        in.mFormatID=kAudioFormatMPEG4AAC;
        in.mFramesPerPacket=1024;
        cookie=lc;
        size=sizeof lc;
        break;
    case 8:
        in.mFormatID=kAudioFormatMPEG4AAC_ELD;
        in.mFramesPerPacket=480;
        cookie=eld;
        size=sizeof eld;
        break;
    default: return false;
    }
    if (AudioConverterNew(&in,&out,&converter)) return false;
    if (AudioConverterSetProperty(converter,kAudioConverterDecompressionMagicCookie,size,cookie)) {
        disposeAudio(NULL);
        return false;
    }
    codec=type;
    return true;
}

typedef struct {
    uint8_t *bytes;
    AudioStreamPacketDescription packet;
} Input;
static OSStatus readPacket(AudioConverterRef decoder, UInt32 *count, AudioBufferList *data,
                           AudioStreamPacketDescription **description, void *opaque) {
    Input *input=opaque;
    if (!input->bytes) { *count=0; return 1; }
    *count=1;
    data->mNumberBuffers=1;
    data->mBuffers[0]=(AudioBuffer){2,input->packet.mDataByteSize,input->bytes};
    if (description) *description=&input->packet;
    input->bytes=NULL;
    return noErr;
}
static void audio(void *ctx, raop_ntp_t *clock, audio_decode_struct *sample) {
    if (!sample || !sample->data || sample->data_len <= 0 || sample->data_len > 65536) return;
    if (sample->ct==1) {
        event('A',sample->data,sample->data_len);
        return;
    }
    if (!configureAudio(sample->ct)) return;
    Input input={sample->data,{0,0,(UInt32)sample->data_len}};
    int16_t pcm[1024*2];
    AudioBufferList outputList={1,{{2,sizeof pcm,pcm}}};
    UInt32 count=sample->ct==2 ? 352 : (sample->ct==8 ? 480 : 1024);
    OSStatus result=AudioConverterFillComplexBuffer(converter,readPacket,&input,&count,&outputList,NULL);
    if (!result && count && count<=1024 && count*4<=outputList.mBuffers[0].mDataByteSize)
        event('A',pcm,count*4);
}


int main(int argc, char **argv) {
    if (argc != 3 || !strlen(argv[1]) || strlen(argv[1]) > 50) return 1;
    unsigned char id[6];
    if (sscanf(argv[2], "%2hhx:%2hhx:%2hhx:%2hhx:%2hhx:%2hhx",
               id, id+1, id+2, id+3, id+4, id+5) != 6) return 1;
    signal(SIGPIPE, SIG_IGN);
    output = fdopen(dup(STDOUT_FILENO), "w");
    if (!output || !freopen("/dev/null", "w", stdout) || !freopen("/dev/null", "w", stderr)) return 2;
    android_dnssd_callbacks_t discovery = {publish, unpublish};
    android_dnssd_set_callbacks(&discovery, NULL);
    int error = 0;
    dnssd_t *dns = dnssd_init(argv[1], strlen(argv[1]), (char *)id, 6, 0, &error);
    if (!dns) return 3;
    raop_callbacks_t callbacks = {.video_process = video, .audio_process = audio,
        .audio_set_client_volume=currentVolume,.audio_stream_ended=audioEnded,.audio_set_volume=volume,
        .video_set_codec_and_size=setCodec,
        .on_video_play=play,.on_video_scrub=scrub,.on_video_rate=rate,.on_video_stop=end,
        .on_video_acquire_playback_info=playbackInfo,.on_video_playlist_remove=removePlaylist,
        .video_reset=reset,.conn_reset=connReset,.get_custom_profile=allProfiles,
        .conn_feedback=ignore,.video_pause=ignore,.video_resume=ignore,
    };
    raop_t *server = raop_init(&callbacks);
    if (!server) return 4;
    raop_set_log_callback(server,discardLog,NULL);
    if (raop_init2(server, 1, argv[2], "") != 0) return 4;
    setMirrorMode(getenv("QS_MIRROR_MODE"));
    qs_apply_mirror_mode(server);
    raop_set_plist(server,"hls",1);
    raop_set_lang(server,"zh-Hans:zh:en","zh-Hans:zh:en","zh-Hans:zh:en");
    dnssd_set_airplay_features(dns,0,1);
    dnssd_set_airplay_features(dns,3,1);
    dnssd_set_airplay_features(dns,4,1);
    dnssd_set_airplay_features(dns,42,1);
    raop_set_dnssd(server, dns);
    unsigned short port = 0;
    if (raop_start_httpd(server, &port) <= 0 || !port) return 5;
    raop_set_port(server, port);
    if (dnssd_register_raop(dns,port) || dnssd_register_airplay(dns,port)) return 6;
    char text[256];
    snprintf(text, sizeof text, "%u", port);
    event('R', text, strlen(text));
    while (fgets(text, sizeof text, stdin)) command(text);
    dnssd_unregister(dns);
    raop_stop_httpd(server);
    raop_destroy(server);
    dnssd_destroy(dns);
    return 0;
}
