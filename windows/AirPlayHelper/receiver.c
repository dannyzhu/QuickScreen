// Optional process adapter for the unmodified vendored UxPlay receiver.
// Only our framed events reach the parent; discard all third-party logging.
#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#include <io.h>
#else
#include <arpa/inet.h>
#include <errno.h>
#endif
#include <pthread.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "android_dnssd_shim.h"
#include "raop.h"

#ifdef _WIN32
// The GUI parent supplies anonymous pipes with CREATE_NO_WINDOW. Keep the
// protocol handles independent of the CRT console and its text translations.
static HANDLE controlPipe, eventPipe;
static int copyPipe(DWORD which, HANDLE *copy) {
    HANDLE self = GetCurrentProcess();
    HANDLE pipe = GetStdHandle(which);
    return pipe && pipe != INVALID_HANDLE_VALUE && GetFileType(pipe) == FILE_TYPE_PIPE &&
           DuplicateHandle(self, pipe, self, copy, 0, FALSE, DUPLICATE_SAME_ACCESS);
}
static void writeAll(const void *data, DWORD length) {
    const unsigned char *p = data;
    while (length) {
        DWORD n = 0;
        if (!WriteFile(eventPipe, p, length, &n, NULL) || !n) _exit(8);
        length -= n;
        p += n;
    }
}
#else
static FILE *output;
#endif
static pthread_mutex_t outLock = PTHREAD_MUTEX_INITIALIZER;
static void event(char kind, const void *bytes, size_t size) {
    if (size > 16*1024*1024) return;
    uint32_t length = htonl((uint32_t)size);
    pthread_mutex_lock(&outLock);
#ifdef _WIN32
    unsigned char header[5] = {(unsigned char)kind};
    memcpy(header+1, &length, 4);
    writeAll(header, sizeof header);
    if (size) writeAll(bytes, (DWORD)size);
#else
    fputc(kind, output);
    fwrite(&length, sizeof length, 1, output);
    if (size) fwrite(bytes, 1, size, output);
    if (fflush(output) || ferror(output)) _exit(0);
#endif
    pthread_mutex_unlock(&outLock);
}

// The parent owns publication on the interface selected by the user.
static int publish(void *context, const char *type, const char *name, uint16_t port,
                   const uint8_t *record, int length) {
    if (!record || length <= 0 || length > 4096) return -1;
    event(strcmp(type, "_raop._tcp.") ? 'D' : 'N', record, length);
    return 0;
}
static void unpublish(void *context, const char *type) {}
#include <math.h>
#include <pthread.h>
static pthread_mutex_t stateLock = PTHREAD_MUTEX_INITIALIZER;
static playback_info_t playback;
static uintptr_t generation;
static bool playingURL;
void qs_watch_controller(bool localPlaylist);

// A sender may reopen its event socket while changing tracks. Only finish
// playback if this is still the same session after the reconnect window.
static void *confirmDisconnect(void *ticket) {
    usleep(1000000);
    pthread_mutex_lock(&stateLock);
    if (playingURL && generation == (uintptr_t)ticket) {
        playingURL = false;
        playback = (playback_info_t){0};
        event('E',NULL,0);
    }
    pthread_mutex_unlock(&stateLock);
    return NULL;
}
void qs_controller_changed(bool connected) {
    pthread_mutex_lock(&stateLock);
    uintptr_t ticket = ++generation;
    if (!connected && playingURL) {
        pthread_t timer;
        if (pthread_create(&timer, NULL, confirmDisconnect, (void *)ticket) == 0)
            pthread_detach(timer);
    }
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
    // Pass the initial FCUP position atomically. Sending a seek just after
    // loadfile can be ignored or discard the newly opened startup fragments.
    if (start > 0 && start <= 1e7 && !strncmp(location, "http://localhost:", 17)) {
        char combined[160];
        int n = snprintf(combined, sizeof combined, "%.9g\n%s", start, location);
        if (n > 0 && (size_t)n < sizeof combined) {
            event('J', combined, n);
            return;
        }
    }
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

#include "../../macos/AirPlayHelper/mirror_mode.h"

static void command(const char *line) {
    if (!strncmp(line,"D ",2)) {
        if (setMirrorMode(line+2)) event('D',line+2,strcspn(line+2,"\r\n"));
        return;
    }
    if (!strcmp(line, "Q")) {
        event('K', NULL, 0);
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

// A read may split a status update or contain several complete commands.
static int readCommands(void) {
    char line[256], chunk[512];
    size_t used = 0;
    for (;;) {
#ifdef _WIN32
        DWORD n;
        if (!ReadFile(controlPipe, chunk, sizeof chunk, &n, NULL))
            return GetLastError() == ERROR_BROKEN_PIPE ? 0 : 7;
#else
        ssize_t n = read(STDIN_FILENO, chunk, sizeof chunk);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return 7;
#endif
        if (!n) return 0;
        for (size_t i = 0; i < (size_t)n; ++i) {
            if (chunk[i] == '\n') {
                if (used < sizeof line) {
                    if (used && line[used-1] == '\r') --used;
                    line[used] = 0;
                    command(line);
                }
                used = 0;
            } else if (used < sizeof line) {
                line[used++] = chunk[i];
            }
        }
    }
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
#include "raop_audio.h"
// RTSP GET /info calls this unconditionally, before any audio packets arrive.
static _Atomic(float) volumeDB = 0;
static double currentVolume(void *ctx) { return volumeDB; }
static void volume(void *ctx, float db) {
    if (!isfinite(db)) return;
    db = fmaxf(-144, fminf(0, db));
    volumeDB = db;
    number('L',db <= -144 ? 0 : powf(10, db / 20));
}
#ifdef _WIN32
int wmain(int argc, wchar_t **wide) {
    char name[51], idArg[18];
    if (argc != 3 || !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[1], -1, name, sizeof name, NULL, NULL)
        || !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[2], -1, idArg, sizeof idArg, NULL, NULL)) return 1;
    char *argv[] = {NULL, name, idArg};
    if (!copyPipe(STD_INPUT_HANDLE, &controlPipe) || !copyPipe(STD_OUTPUT_HANDLE, &eventPipe) ||
        !freopen("NUL", "w", stdout) || !freopen("NUL", "w", stderr)) return 2;
#else
int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    output = fdopen(dup(STDOUT_FILENO), "w");
    if (!output || !freopen("/dev/null", "w", stdout) || !freopen("/dev/null", "w", stderr)) return 2;
#endif
    if (argc != 3 || !strlen(argv[1]) || strlen(argv[1]) > 50) return 1;
    unsigned char id[6];
    if (sscanf(argv[2], "%2hhx:%2hhx:%2hhx:%2hhx:%2hhx:%2hhx",
               id, id+1, id+2, id+3, id+4, id+5) != 6) return 1;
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
    int result = readCommands();
    dnssd_unregister(dns);
    raop_stop_httpd(server);
    raop_destroy(server);
    dnssd_destroy(dns);
    return result;
}
