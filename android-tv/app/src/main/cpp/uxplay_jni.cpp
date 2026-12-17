#include <jni.h>
#include <android/log.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <mutex>
#include <string>
#include <vector>

#ifdef HAVE_UXPLAY_CORE
#include "android_dnssd_shim.h"
#include "dnssd.h"
#include "logger.h"
#include "raop.h"
#include "stream.h"
#endif

#define LOG_TAG "QuickScreenUxPlayJNI"
#define LOGD(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

class ScopedJniEnv {
public:
    explicit ScopedJniEnv(JavaVM *vm) : vm_(vm) {
        if (!vm_) return;
        jint rc = vm_->GetEnv(reinterpret_cast<void **>(&env_), JNI_VERSION_1_6);
        if (rc == JNI_EDETACHED) {
            if (vm_->AttachCurrentThread(&env_, nullptr) == JNI_OK) {
                attached_ = true;
            } else {
                env_ = nullptr;
            }
        } else if (rc != JNI_OK) {
            env_ = nullptr;
        }
    }

    ~ScopedJniEnv() {
        if (attached_ && vm_) {
            vm_->DetachCurrentThread();
        }
    }

    JNIEnv *get() const { return env_; }

private:
    JavaVM *vm_ = nullptr;
    JNIEnv *env_ = nullptr;
    bool attached_ = false;
};

struct HlsPlaybackSnapshot {
    bool isPlaying = false;
    double positionSec = 0.0;
    double durationSec = 0.0;
};

struct UxPlayContext {
    JavaVM *vm = nullptr;
    jobject callbackObj = nullptr;

    jmethodID onRegisterMdns = nullptr;
    jmethodID onUnregisterMdns = nullptr;
    jmethodID onMirrorStart = nullptr;
    jmethodID onMirrorStartWithFormat = nullptr;
    jmethodID onVideoFormat = nullptr;
    jmethodID onVideoNal = nullptr;
    jmethodID onHlsUrl = nullptr;
    jmethodID onHlsScrub = nullptr;
    jmethodID onHlsRate = nullptr;
    jmethodID onHlsStop = nullptr;
    jmethodID onRaopAudio = nullptr;
    jmethodID onAudioFlush = nullptr;
    jmethodID onAudioMetadata = nullptr;
    jmethodID onSessionEnded = nullptr;

    std::mutex mutex;
    std::string broadcastName;
    std::string deviceId;
    std::string hwAddrStr;
    unsigned char hwAddrBytes[6] = {0};
    std::string activePin;
    std::string activeClientName = "Apple 设备";
    uint16_t boundPort = 0;
    unsigned char dnssdPinPw = 0;
    std::atomic<bool> running{false};
    std::atomic<bool> mirrorActive{false};
    std::atomic<bool> mirrorVideoRunning{false};
    std::atomic<bool> videoPaused{false};
    std::atomic<int> openConnections{0};
    std::atomic<int64_t> lastFeedbackNs{0};
    std::atomic<int64_t> lastMirrorVideoPtsUs{0};
    std::atomic<double> clientVolumeDb{0.0};

    std::mutex hlsMutex;
    HlsPlaybackSnapshot hlsPlayback;

#ifdef HAVE_UXPLAY_CORE
    raop_t *raop = nullptr;
    dnssd_t *dnssd = nullptr;
#endif
};

UxPlayContext g_ctx;

std::string jstringToStd(JNIEnv *env, jstring jstr) {
    if (!jstr) return {};
    const char *chars = env->GetStringUTFChars(jstr, nullptr);
    if (!chars) return {};
    std::string out(chars);
    env->ReleaseStringUTFChars(jstr, chars);
    return out;
}

void deriveHardwareAddress(const std::string &deviceId, unsigned char outBytes[6], std::string &outMacStr) {
    // Deterministic 6-byte locally administered unicast MAC from deviceId
    uint64_t h1 = 14695981039346656037ULL;
    uint64_t h2 = 0x9e3779b97f4a7c15ULL;
    for (unsigned char c : deviceId) {
        h1 ^= c;
        h1 *= 1099511628211ULL;
        h2 ^= (c + 0x55U);
        h2 *= 0xbf58476d1ce4e5b9ULL;
    }
    outBytes[0] = static_cast<unsigned char>(((h1 & 0xFFU) & 0xFEU) | 0x02U);
    outBytes[1] = static_cast<unsigned char>((h1 >> 8) & 0xFFU);
    outBytes[2] = static_cast<unsigned char>((h1 >> 16) & 0xFFU);
    outBytes[3] = static_cast<unsigned char>((h2) & 0xFFU);
    outBytes[4] = static_cast<unsigned char>((h2 >> 8) & 0xFFU);
    outBytes[5] = static_cast<unsigned char>((h2 >> 16) & 0xFFU);

    char buf[32] = {0};
    std::snprintf(buf, sizeof(buf), "%02X:%02X:%02X:%02X:%02X:%02X",
                  outBytes[0], outBytes[1], outBytes[2], outBytes[3], outBytes[4], outBytes[5]);
    outMacStr = buf;
}

// Inspect Annex-B NALUs to classify codec config (SPS/PPS/VPS), IDR keyframe,
// and the byte offset of the first non-CSD NALU start code after leading CSD NALUs.
void inspectAnnexBNals(
    const uint8_t *data,
    int len,
    bool isHevc,
    bool &hasCsd,
    bool &hasIdr,
    bool &hasVcl,
    int &firstNonCsdStartCodeOffset
) {
    hasCsd = false;
    hasIdr = false;
    hasVcl = false;
    firstNonCsdStartCodeOffset = -1;
    if (!data || len < 5) return;

    int i = 0;
    while (i + 3 < len) {
        int startCodeLen = 0;
        if (i + 4 < len && data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x00 && data[i + 3] == 0x01) {
            startCodeLen = 4;
        } else if (data[i] == 0x00 && data[i + 1] == 0x00 && data[i + 2] == 0x01) {
            startCodeLen = 3;
        }
        if (startCodeLen > 0) {
            int nalIdx = i + startCodeLen;
            if (nalIdx < len) {
                uint8_t header = data[nalIdx];
                bool isCsdNal = false;
                if (isHevc) {
                    uint8_t nalType = (header >> 1) & 0x3F;
                    if (nalType == 32 || nalType == 33 || nalType == 34) {
                        hasCsd = true;
                        isCsdNal = true;
                    } else if (nalType >= 16 && nalType <= 21) {
                        hasIdr = true;
                        hasVcl = true;
                    } else if (nalType < 32) {
                        hasVcl = true;
                    }
                } else {
                    uint8_t nalType = header & 0x1F;
                    if (nalType == 7 || nalType == 8) {
                        hasCsd = true;
                        isCsdNal = true;
                    } else if (nalType == 5) {
                        hasIdr = true;
                        hasVcl = true;
                    } else if (nalType >= 1 && nalType <= 4) {
                        hasVcl = true;
                    }
                }
                if (!isCsdNal && hasCsd && firstNonCsdStartCodeOffset < 0) {
                    firstNonCsdStartCodeOffset = i;
                }
            }
            i += startCodeLen;
        } else {
            i++;
        }
    }
}

uint64_t currentRealtimeNs() {
    struct timespec ts{};
    if (clock_gettime(CLOCK_REALTIME, &ts) == 0) {
        return static_cast<uint64_t>(ts.tv_sec) * 1000000000ULL + static_cast<uint64_t>(ts.tv_nsec);
    }
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count());
}

// Unified AirPlay mirroring A/V clock base (CLOCK_REALTIME matching raop_ntp_get_local_time).
// Clamps minor backward jitter (< 500ms) to prevPtsUs + 1 for monotonic MediaCodec input without
// drifting away from CLOCK_REALTIME.
int64_t resolveMirrorVideoPtsUs(uint64_t ntpTimeLocalNs, uint64_t fallbackRealtimeNs, int64_t prevPtsUs) {
    const uint64_t rawNs = (ntpTimeLocalNs > 0ULL) ? ntpTimeLocalNs : fallbackRealtimeNs;
    const int64_t candidateUs = static_cast<int64_t>(rawNs / 1000ULL);
    if (prevPtsUs > 0 && candidateUs <= prevPtsUs) {
        const int64_t backwardDeltaUs = prevPtsUs - candidateUs;
        if (backwardDeltaUs < 500000LL) {
            return prevPtsUs + 1LL;
        }
    }
    return candidateUs;
}

int64_t resolveRaopAudioPtsMs(uint64_t ntpTimeLocalNs, uint64_t fallbackRealtimeNs) {
    const uint64_t rawNs = (ntpTimeLocalNs > 0ULL) ? ntpTimeLocalNs : fallbackRealtimeNs;
    return static_cast<int64_t>(rawNs / 1000000ULL);
}

#ifdef HAVE_UXPLAY_CORE

void configureDnssdFeatures(dnssd_t *dnssd) {
    // Keep dnssd_init's default FEATURES_1 = 0x5A7FFEE6 (bit 27 SupportsLegacyPairing ON)
    // and enable AirPlay video v1, volume control, HLS video, and HEVC mirroring -> 0x5A7FFEF7,0x400.
    dnssd_set_airplay_features(dnssd, 0, 1);  // AirPlay video v1
    dnssd_set_airplay_features(dnssd, 3, 1);  // Volume control for video
    dnssd_set_airplay_features(dnssd, 4, 1);  // HLS video
    dnssd_set_airplay_features(dnssd, 42, 1); // HEVC / H.265 mirroring
}

int androidDnssdOnRegister(
    void * /*user_data*/,
    const char *serviceType,
    const char *instanceName,
    uint16_t port,
    const uint8_t *txtWire,
    int txtLen
) {
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onRegisterMdns) return -1;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return -1;

    jstring jType = env->NewStringUTF(serviceType ? serviceType : "");
    jstring jName = env->NewStringUTF(instanceName ? instanceName : "");
    jbyteArray jTxt = env->NewByteArray(txtLen > 0 ? txtLen : 0);
    if (jTxt && txtWire && txtLen > 0) {
        env->SetByteArrayRegion(jTxt, 0, txtLen, reinterpret_cast<const jbyte *>(txtWire));
    }

    jboolean ok = env->CallBooleanMethod(
        g_ctx.callbackObj,
        g_ctx.onRegisterMdns,
        jType,
        jName,
        static_cast<jint>(port),
        jTxt
    );
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        ok = JNI_FALSE;
    }

    if (jType) env->DeleteLocalRef(jType);
    if (jName) env->DeleteLocalRef(jName);
    if (jTxt) env->DeleteLocalRef(jTxt);
    return ok ? 0 : -1;
}

void androidDnssdOnUnregister(void * /*user_data*/, const char *serviceType) {
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onUnregisterMdns) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;

    jstring jType = env->NewStringUTF(serviceType ? serviceType : "");
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onUnregisterMdns, jType);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
    }
    if (jType) env->DeleteLocalRef(jType);
}

void uxplayLogCb(void * /*cls*/, int level, const char *msg) {
    if (!msg) return;
    switch (level) {
        case LOGGER_ERR:
        case LOGGER_CRIT:
        case LOGGER_ALERT:
        case LOGGER_EMERG:
            LOGE("[UxPlay] %s", msg);
            break;
        case LOGGER_WARNING:
            LOGW("[UxPlay] %s", msg);
            break;
        case LOGGER_INFO:
        case LOGGER_NOTICE:
            LOGI("[UxPlay] %s", msg);
            break;
        default:
            LOGD("[UxPlay] %s", msg);
            break;
    }
}

void cbReportClientRequest(void * /*cls*/, char * /*deviceid*/, char * /*model*/, char *name, bool *admit) {
    if (name && name[0] != '\0') {
        std::lock_guard<std::mutex> lock(g_ctx.mutex);
        g_ctx.activeClientName = name;
    }
    if (admit) {
        *admit = g_ctx.running.load();
    }
}

void cbConnInit(void * /*cls*/) {
    int count = ++g_ctx.openConnections;
    LOGI("UxPlay client connected (open=%d)", count);
}

void notifySessionEnded(const char *reason) {
    g_ctx.mirrorActive.store(false);
    g_ctx.lastMirrorVideoPtsUs.store(0);
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onSessionEnded) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;
    jstring jReason = env->NewStringUTF(reason ? reason : "airplay_ended");
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onSessionEnded, jReason);
    if (env->ExceptionCheck()) env->ExceptionClear();
    if (jReason) env->DeleteLocalRef(jReason);
}

void cbConnDestroy(void * /*cls*/) {
    int count = --g_ctx.openConnections;
    if (count < 0) {
        g_ctx.openConnections.store(0);
        count = 0;
    }
    LOGI("UxPlay client disconnected (open=%d)", count);
    if (count == 0) {
        notifySessionEnded("airplay_disconnected");
    }
}

void cbConnReset(void * /*cls*/, int reason) {
    LOGI("UxPlay connection reset (reason=%d)", reason);
    notifySessionEnded("airplay_reset");
}

void cbVideoReset(void * /*cls*/, reset_type_t resetType) {
    LOGI("UxPlay video_reset (type=%d)", static_cast<int>(resetType));
    g_ctx.lastMirrorVideoPtsUs.store(0);
    if (resetType == RESET_TYPE_RTP_SHUTDOWN || resetType == RESET_TYPE_HLS_SHUTDOWN ||
        resetType == RESET_TYPE_HLS_EOS) {
        notifySessionEnded("airplay_video_stopped");
    }
}

bool ensureMirrorAdmitted(JNIEnv *env, bool isHevc, int width, int height) {
    if (g_ctx.mirrorActive.load()) return true;
    if (!env || !g_ctx.callbackObj || (!g_ctx.onMirrorStartWithFormat && !g_ctx.onMirrorStart)) return false;
    if (!g_ctx.mirrorActive.exchange(true)) {
        g_ctx.lastMirrorVideoPtsUs.store(0);
        std::string clientName;
        {
            std::lock_guard<std::mutex> lock(g_ctx.mutex);
            clientName = g_ctx.activeClientName;
        }
        jstring jClient = env->NewStringUTF(clientName.c_str());
        jboolean admitted = JNI_FALSE;
        if (g_ctx.onMirrorStartWithFormat) {
            admitted = env->CallBooleanMethod(
                g_ctx.callbackObj,
                g_ctx.onMirrorStartWithFormat,
                jClient,
                isHevc ? JNI_TRUE : JNI_FALSE,
                static_cast<jint>(width),
                static_cast<jint>(height)
            );
        } else if (g_ctx.onMirrorStart) {
            admitted = env->CallBooleanMethod(g_ctx.callbackObj, g_ctx.onMirrorStart, jClient);
        }
        if (env->ExceptionCheck()) {
            env->ExceptionClear();
            admitted = JNI_FALSE;
        }
        if (jClient) env->DeleteLocalRef(jClient);
        if (!admitted) {
            g_ctx.mirrorActive.store(false);
            return false;
        }
    }
    return true;
}

int cbVideoSetCodecAndSize(
    void * /*cls*/,
    video_codec_t codec,
    unsigned short widthSource,
    unsigned short heightSource,
    unsigned short /*xOffset*/,
    unsigned short /*yOffset*/,
    unsigned short width,
    unsigned short height
) {
    if (!g_ctx.running.load() || !g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onVideoFormat) return 0;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return 0;

    bool isHevcBool = (codec == VIDEO_CODEC_H265);
    int w = (widthSource > 0) ? widthSource : width;
    int h = (heightSource > 0) ? heightSource : height;

    if (!ensureMirrorAdmitted(env, isHevcBool, w, h)) return -1;

    jboolean isHevc = isHevcBool ? JNI_TRUE : JNI_FALSE;
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onVideoFormat, isHevc, static_cast<jint>(w), static_cast<jint>(h));
    if (env->ExceptionCheck()) env->ExceptionClear();
    return 0;
}

void cbVideoProcess(void * /*cls*/, raop_ntp_t * /*ntp*/, video_decode_struct *data) {
    if (!g_ctx.running.load() || !data || !data->data || data->data_len <= 0) return;
    if (!g_ctx.vm || !g_ctx.callbackObj) return;

    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;

    if (!ensureMirrorAdmitted(env, data->is_h265, 0, 0)) return;

    bool hasCsd = false;
    bool hasIdr = false;
    bool hasVcl = false;
    int firstNonCsdStartCodeOffset = -1;
    inspectAnnexBNals(
        data->data,
        data->data_len,
        data->is_h265,
        hasCsd,
        hasIdr,
        hasVcl,
        firstNonCsdStartCodeOffset
    );

    jboolean isHevc = data->is_h265 ? JNI_TRUE : JNI_FALSE;
    const uint64_t fallbackRealtimeNs = (data->ntp_time_local > 0ULL) ? 0ULL : currentRealtimeNs();
    const int64_t prevPtsUs = g_ctx.lastMirrorVideoPtsUs.load();
    const int64_t resolvedPtsUs = resolveMirrorVideoPtsUs(data->ntp_time_local, fallbackRealtimeNs, prevPtsUs);
    g_ctx.lastMirrorVideoPtsUs.store(resolvedPtsUs);
    jlong ptsUs = static_cast<jlong>(resolvedPtsUs);

    auto emitVideoNal = [&](const uint8_t *buf, int bufLen, jboolean isCodecConfig, jboolean isKeyFrame) {
        if (!buf || bufLen <= 0) return;
        jbyteArray arr = env->NewByteArray(static_cast<jsize>(bufLen));
        if (!arr) return;
        env->SetByteArrayRegion(arr, 0, static_cast<jsize>(bufLen), reinterpret_cast<const jbyte *>(buf));
        env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onVideoNal, arr, ptsUs, isCodecConfig, isKeyFrame, isHevc);
        if (env->ExceptionCheck()) env->ExceptionClear();
        env->DeleteLocalRef(arr);
    };

    if (hasCsd && hasVcl && firstNonCsdStartCodeOffset > 0 && firstNonCsdStartCodeOffset < data->data_len) {
        emitVideoNal(data->data, firstNonCsdStartCodeOffset, JNI_TRUE, JNI_FALSE);
        emitVideoNal(
            data->data + firstNonCsdStartCodeOffset,
            data->data_len - firstNonCsdStartCodeOffset,
            JNI_FALSE,
            hasIdr ? JNI_TRUE : JNI_FALSE
        );
    } else {
        // Pure CSD (SPS/PPS/VPS without VCL slice) -> BUFFER_FLAG_CODEC_CONFIG only.
        // IDR slice without leading CSD -> BUFFER_FLAG_KEY_FRAME only (never both!).
        jboolean isCodecConfig = (hasCsd && !hasVcl) ? JNI_TRUE : JNI_FALSE;
        jboolean isKeyFrame = hasIdr ? JNI_TRUE : JNI_FALSE;
        emitVideoNal(data->data, data->data_len, isCodecConfig, isKeyFrame);
    }
}

void cbAudioProcess(void * /*cls*/, raop_ntp_t * /*ntp*/, audio_decode_struct *data) {
    if (!g_ctx.running.load() || !data || !data->data || data->data_len <= 0) return;
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onRaopAudio) return;

    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;

    jbyteArray arr = env->NewByteArray(static_cast<jsize>(data->data_len));
    if (!arr) return;
    env->SetByteArrayRegion(arr, 0, static_cast<jsize>(data->data_len), reinterpret_cast<const jbyte *>(data->data));

    const uint64_t fallbackRealtimeNs = (data->ntp_time_local > 0ULL) ? 0ULL : currentRealtimeNs();
    jlong ptsMs = static_cast<jlong>(resolveRaopAudioPtsMs(data->ntp_time_local, fallbackRealtimeNs));
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onRaopAudio, static_cast<jint>(data->ct), arr, ptsMs);
    if (env->ExceptionCheck()) env->ExceptionClear();
    env->DeleteLocalRef(arr);
}

void cbAudioFlush(void * /*cls*/) {
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onAudioFlush) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onAudioFlush);
    if (env->ExceptionCheck()) env->ExceptionClear();
}

static bool parseDmapHeader(const uint8_t *hdr, char tagOut[5], int &lenOut) {
    for (int i = 0; i < 4; ++i) {
        if (hdr[i] < 0x20 || hdr[i] > 0x7E) return false;
        tagOut[i] = static_cast<char>(hdr[i]);
    }
    tagOut[4] = '\0';
    lenOut = (static_cast<int>(hdr[4]) << 24) |
             (static_cast<int>(hdr[5]) << 16) |
             (static_cast<int>(hdr[6]) << 8) |
             static_cast<int>(hdr[7]);
    return lenOut >= 0;
}

void cbAudioSetMetadata(void * /*cls*/, const void *buffer, int buflen) {
    if (!buffer || buflen < 8) return;
    const auto *p = static_cast<const uint8_t *>(buffer);
    char tag[5] = {0};
    int len = 0;
    if (!parseDmapHeader(p, tag, len) || std::strcmp(tag, "mlit") != 0) return;
    p += 8;
    buflen -= 8;
    if (len < buflen) buflen = len;

    std::string title, artist, album;
    while (buflen >= 8) {
        int itemLen = 0;
        if (!parseDmapHeader(p, tag, itemLen)) break;
        p += 8;
        buflen -= 8;
        if (itemLen > buflen) break;
        if (std::strcmp(tag, "minm") == 0) {
            title.assign(reinterpret_cast<const char *>(p), static_cast<size_t>(itemLen));
        } else if (std::strcmp(tag, "asar") == 0) {
            artist.assign(reinterpret_cast<const char *>(p), static_cast<size_t>(itemLen));
        } else if (std::strcmp(tag, "asal") == 0) {
            album.assign(reinterpret_cast<const char *>(p), static_cast<size_t>(itemLen));
        }
        p += itemLen;
        buflen -= itemLen;
    }

    if (title.empty() && artist.empty() && album.empty()) return;
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onAudioMetadata) return;

    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;

    std::string clientName;
    {
        std::lock_guard<std::mutex> lock(g_ctx.mutex);
        clientName = g_ctx.activeClientName;
    }

    jstring jClient = env->NewStringUTF(clientName.c_str());
    jstring jTitle = env->NewStringUTF(title.c_str());
    jstring jArtist = env->NewStringUTF(artist.c_str());
    jstring jAlbum = env->NewStringUTF(album.c_str());
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onAudioMetadata, jClient, jTitle, jArtist, jAlbum);
    if (env->ExceptionCheck()) env->ExceptionClear();
    if (jClient) env->DeleteLocalRef(jClient);
    if (jTitle) env->DeleteLocalRef(jTitle);
    if (jArtist) env->DeleteLocalRef(jArtist);
    if (jAlbum) env->DeleteLocalRef(jAlbum);
}

void cbOnVideoPlay(void * /*cls*/, const char *location, const float startPosition) {
    if (!location || !g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onHlsUrl) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;

    std::string clientName;
    {
        std::lock_guard<std::mutex> lock(g_ctx.mutex);
        clientName = g_ctx.activeClientName;
    }
    {
        std::lock_guard<std::mutex> lock(g_ctx.hlsMutex);
        g_ctx.hlsPlayback.isPlaying = true;
        g_ctx.hlsPlayback.positionSec = static_cast<double>(startPosition);
        g_ctx.hlsPlayback.durationSec = 0.0;
    }

    jstring jClient = env->NewStringUTF(clientName.c_str());
    jstring jUrl = env->NewStringUTF(location);
    env->CallBooleanMethod(g_ctx.callbackObj, g_ctx.onHlsUrl, jClient, jUrl, static_cast<jdouble>(startPosition));
    if (env->ExceptionCheck()) env->ExceptionClear();
    if (jClient) env->DeleteLocalRef(jClient);
    if (jUrl) env->DeleteLocalRef(jUrl);
}

void cbOnVideoScrub(void * /*cls*/, const float position) {
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onHlsScrub) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onHlsScrub, static_cast<jdouble>(position));
    if (env->ExceptionCheck()) env->ExceptionClear();
}

void cbOnVideoRate(void * /*cls*/, const float rate) {
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onHlsRate) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onHlsRate, static_cast<jfloat>(rate));
    if (env->ExceptionCheck()) env->ExceptionClear();
}

void cbOnVideoStop(void * /*cls*/) {
    {
        std::lock_guard<std::mutex> lock(g_ctx.hlsMutex);
        g_ctx.hlsPlayback.isPlaying = false;
    }
    if (!g_ctx.vm || !g_ctx.callbackObj || !g_ctx.onHlsStop) return;
    ScopedJniEnv scoped(g_ctx.vm);
    JNIEnv *env = scoped.get();
    if (!env) return;
    env->CallVoidMethod(g_ctx.callbackObj, g_ctx.onHlsStop);
    if (env->ExceptionCheck()) env->ExceptionClear();
}

void cbOnVideoAcquirePlaybackInfo(void * /*cls*/, playback_info_t *info) {
    if (!info) return;
    HlsPlaybackSnapshot snap;
    {
        std::lock_guard<std::mutex> lock(g_ctx.hlsMutex);
        snap = g_ctx.hlsPlayback;
    }
    info->duration = snap.durationSec;
    info->position = snap.positionSec;
    info->seek_start = 0.0;
    info->seek_duration = snap.durationSec;
    info->rate = snap.isPlaying ? 1.0f : 0.0f;
    info->ready_to_play = true;
    info->playback_buffer_empty = false;
    info->playback_buffer_full = true;
    info->playback_likely_to_keep_up = true;
}

float cbOnVideoPlaylistRemove(void * /*cls*/) {
    std::lock_guard<std::mutex> lock(g_ctx.hlsMutex);
    return static_cast<float>(g_ctx.hlsPlayback.positionSec);
}

const char *cbPasswd(void * /*cls*/, int *len) {
    // Thread-local copy ensures returned pointer remains valid after mutex unlock.
    thread_local std::string tlsPin;
    {
        std::lock_guard<std::mutex> lock(g_ctx.mutex);
        tlsPin = g_ctx.activePin;
    }
    if (tlsPin.empty()) {
        if (len) *len = 0;
        return nullptr;
    }
    if (len) *len = static_cast<int>(tlsPin.size());
    return tlsPin.c_str();
}

double cbAudioSetClientVolume(void * /*cls*/) {
    // AirPlay/RAOP dB volume scale: 0.0 = unity/max, -30.0 = quiet, -144.0 = mute
    return g_ctx.clientVolumeDb.load();
}

void cbAudioSetVolume(void * /*cls*/, float volume) {
    if (std::isfinite(volume)) {
        double clamped = static_cast<double>(volume);
        if (clamped > 0.0) clamped = 0.0;
        if (clamped < -144.0) clamped = -144.0;
        g_ctx.clientVolumeDb.store(clamped);
    }
    LOGD("UxPlay audio_set_volume: %.2f dB", volume);
}

void cbConnFeedback(void * /*cls*/) {
    auto nowNs = std::chrono::duration_cast<std::chrono::nanoseconds>(
                     std::chrono::steady_clock::now().time_since_epoch())
                     .count();
    g_ctx.lastFeedbackNs.store(static_cast<int64_t>(nowNs));
}

void cbVideoPause(void * /*cls*/) {
    g_ctx.videoPaused.store(true);
    LOGD("UxPlay video_pause");
}

void cbVideoResume(void * /*cls*/) {
    g_ctx.videoPaused.store(false);
    LOGD("UxPlay video_resume");
}

void cbVideoFlush(void * /*cls*/) {
    LOGD("UxPlay video_flush");
}

void cbAudioSetCoverart(void * /*cls*/, const void * /*buffer*/, int buflen) {
    LOGD("UxPlay audio_set_coverart (%d bytes)", buflen);
}

void cbAudioStopCoverartRendering(void * /*cls*/) {
    LOGD("UxPlay audio_stop_coverart_rendering");
}

void cbAudioRemoteControlId(void * /*cls*/, const char *dacpId, const char *activeRemoteHeader) {
    LOGD("UxPlay audio_remote_control_id (dacp=%s, activeRemote=%s)",
         dacpId ? dacpId : "", activeRemoteHeader ? activeRemoteHeader : "");
}

void cbAudioSetProgress(void * /*cls*/, uint32_t * /*start*/, uint32_t * /*curr*/, uint32_t * /*end*/) {
    // Optional playback progress update for RAOP audio
}

void cbAudioGetFormat(
    void * /*cls*/,
    unsigned char *ct,
    unsigned short *spf,
    bool *usingScreen,
    bool *isMedia,
    uint64_t *audioFormat
) {
    LOGD("UxPlay audio_get_format (ct=%u, spf=%u, screen=%d, media=%d, fmt=%llu)",
         ct ? static_cast<unsigned>(*ct) : 0U,
         spf ? static_cast<unsigned>(*spf) : 0U,
         (usingScreen && *usingScreen) ? 1 : 0,
         (isMedia && *isMedia) ? 1 : 0,
         audioFormat ? static_cast<unsigned long long>(*audioFormat) : 0ULL);
}

void cbMirrorVideoRunning(void * /*cls*/, bool isRunning) {
    g_ctx.mirrorVideoRunning.store(isRunning);
    LOGI("UxPlay mirror_video_running=%d", isRunning ? 1 : 0);
}

void cbDisplayPin(void * /*cls*/, char *pin) {
    LOGI("UxPlay display_pin requested (len=%zu)", pin ? std::strlen(pin) : 0U);
}

void cbRegisterClient(void * /*cls*/, const char *deviceId, const char * /*pkStr*/, const char *name) {
    LOGI("UxPlay register_client (device=%s, name=%s)",
         deviceId ? deviceId : "", name ? name : "");
}

bool cbCheckRegister(void * /*cls*/, const char * /*pkStr*/) {
    return true;
}

void cbExportDacp(void * /*cls*/, const char * /*activeRemote*/, const char * /*dacpId*/) {
    // Optional DACP export no-op
}

void cbGetCustomProfile(void * /*cls*/, const char **customProfile) {
    static const char *kAndroidTvHlsProfile = "AVC:2160,1080;HEVC:2160,2160;VP9:0,0;AV1:0,0";
    if (customProfile) {
        *customProfile = kAndroidTvHlsProfile;
    }
}

raop_callbacks_t buildRaopCallbacks() {
    raop_callbacks_t raopCbs{};
    std::memset(&raopCbs, 0, sizeof(raopCbs));
    raopCbs.cls = &g_ctx;
    raopCbs.audio_process = cbAudioProcess;
    raopCbs.video_process = cbVideoProcess;
    raopCbs.video_pause = cbVideoPause;
    raopCbs.video_resume = cbVideoResume;
    raopCbs.conn_feedback = cbConnFeedback;
    raopCbs.conn_reset = cbConnReset;
    raopCbs.video_reset = cbVideoReset;
    raopCbs.video_set_codec_and_size = cbVideoSetCodecAndSize;
    raopCbs.conn_init = cbConnInit;
    raopCbs.conn_destroy = cbConnDestroy;
    raopCbs.audio_flush = cbAudioFlush;
    raopCbs.video_flush = cbVideoFlush;
    raopCbs.audio_set_client_volume = cbAudioSetClientVolume;
    raopCbs.audio_set_volume = cbAudioSetVolume;
    raopCbs.audio_set_metadata = cbAudioSetMetadata;
    raopCbs.audio_set_coverart = cbAudioSetCoverart;
    raopCbs.audio_stop_coverart_rendering = cbAudioStopCoverartRendering;
    raopCbs.audio_remote_control_id = cbAudioRemoteControlId;
    raopCbs.audio_set_progress = cbAudioSetProgress;
    raopCbs.audio_get_format = cbAudioGetFormat;
    raopCbs.mirror_video_running = cbMirrorVideoRunning;
    raopCbs.report_client_request = cbReportClientRequest;
    raopCbs.display_pin = cbDisplayPin;
    raopCbs.register_client = cbRegisterClient;
    raopCbs.check_register = cbCheckRegister;
    raopCbs.passwd = cbPasswd;
    raopCbs.export_dacp = cbExportDacp;
    raopCbs.on_video_play = cbOnVideoPlay;
    raopCbs.on_video_scrub = cbOnVideoScrub;
    raopCbs.on_video_rate = cbOnVideoRate;
    raopCbs.on_video_stop = cbOnVideoStop;
    raopCbs.on_video_acquire_playback_info = cbOnVideoAcquirePlaybackInfo;
    raopCbs.on_video_playlist_remove = cbOnVideoPlaylistRemove;
    raopCbs.get_custom_profile = cbGetCustomProfile;
    return raopCbs;
}

bool validateRaopCallbacks(const raop_callbacks_t &cbs) {
    struct Entry {
        const char *name;
        bool present;
    };
    const Entry required[] = {
        {"cls", cbs.cls != nullptr},
        {"audio_process", cbs.audio_process != nullptr},
        {"video_process", cbs.video_process != nullptr},
        {"video_pause", cbs.video_pause != nullptr},
        {"video_resume", cbs.video_resume != nullptr},
        {"conn_feedback", cbs.conn_feedback != nullptr},
        {"conn_reset", cbs.conn_reset != nullptr},
        {"video_reset", cbs.video_reset != nullptr},
        {"video_set_codec_and_size", cbs.video_set_codec_and_size != nullptr},
        {"conn_init", cbs.conn_init != nullptr},
        {"conn_destroy", cbs.conn_destroy != nullptr},
        {"audio_flush", cbs.audio_flush != nullptr},
        {"video_flush", cbs.video_flush != nullptr},
        {"audio_set_client_volume", cbs.audio_set_client_volume != nullptr},
        {"audio_set_volume", cbs.audio_set_volume != nullptr},
        {"audio_set_metadata", cbs.audio_set_metadata != nullptr},
        {"audio_set_coverart", cbs.audio_set_coverart != nullptr},
        {"audio_stop_coverart_rendering", cbs.audio_stop_coverart_rendering != nullptr},
        {"audio_remote_control_id", cbs.audio_remote_control_id != nullptr},
        {"audio_set_progress", cbs.audio_set_progress != nullptr},
        {"audio_get_format", cbs.audio_get_format != nullptr},
        {"mirror_video_running", cbs.mirror_video_running != nullptr},
        {"report_client_request", cbs.report_client_request != nullptr},
        {"display_pin", cbs.display_pin != nullptr},
        {"register_client", cbs.register_client != nullptr},
        {"check_register", cbs.check_register != nullptr},
        {"passwd", cbs.passwd != nullptr},
        {"export_dacp", cbs.export_dacp != nullptr},
        {"on_video_play", cbs.on_video_play != nullptr},
        {"on_video_scrub", cbs.on_video_scrub != nullptr},
        {"on_video_rate", cbs.on_video_rate != nullptr},
        {"on_video_stop", cbs.on_video_stop != nullptr},
        {"on_video_acquire_playback_info", cbs.on_video_acquire_playback_info != nullptr},
        {"on_video_playlist_remove", cbs.on_video_playlist_remove != nullptr},
        {"get_custom_profile", cbs.get_custom_profile != nullptr},
    };
    bool ok = true;
    for (const auto &entry : required) {
        if (!entry.present) {
            LOGE("UxPlay raop_callbacks_t validation FAILED: '%s' is null!", entry.name);
            ok = false;
        }
    }
    return ok;
}

bool reinitAndRegisterDnssdLocked() {
    if (!g_ctx.raop || !g_ctx.running.load() || g_ctx.boundPort == 0) {
        return false;
    }
    if (g_ctx.dnssd) {
        dnssd_unregister_raop(g_ctx.dnssd);
        dnssd_unregister_airplay(g_ctx.dnssd);
        dnssd_destroy(g_ctx.dnssd);
        g_ctx.dnssd = nullptr;
    }

    int dnssdErr = 0;
    g_ctx.dnssd = dnssd_init(
        g_ctx.broadcastName.c_str(),
        static_cast<int>(g_ctx.broadcastName.size()),
        reinterpret_cast<const char *>(g_ctx.hwAddrBytes),
        6,
        g_ctx.dnssdPinPw,
        &dnssdErr
    );
    if (!g_ctx.dnssd || dnssdErr != DNSSD_ERROR_NOERROR) {
        LOGE("Failed to re-init dnssd ('%s', pin_pw=%u): err=%d",
             g_ctx.broadcastName.c_str(), static_cast<unsigned>(g_ctx.dnssdPinPw), dnssdErr);
        return false;
    }
    configureDnssdFeatures(g_ctx.dnssd);
    raop_set_dnssd(g_ctx.raop, g_ctx.dnssd);
    int r1 = dnssd_register_raop(g_ctx.dnssd, g_ctx.boundPort);
    int r2 = dnssd_register_airplay(g_ctx.dnssd, g_ctx.boundPort);
    LOGI("UxPlay re-advertised as '%s' on port %u (pin_pw=%u, raop=%d, airplay=%d)",
         g_ctx.broadcastName.c_str(), g_ctx.boundPort, static_cast<unsigned>(g_ctx.dnssdPinPw), r1, r2);
    return (r1 == 0 && r2 == 0);
}

void teardownNativeLocked() {
    g_ctx.running.store(false);
    g_ctx.mirrorActive.store(false);
    g_ctx.mirrorVideoRunning.store(false);
    g_ctx.videoPaused.store(false);
    g_ctx.openConnections.store(0);
    g_ctx.lastMirrorVideoPtsUs.store(0);
    if (g_ctx.dnssd) {
        dnssd_unregister_raop(g_ctx.dnssd);
        dnssd_unregister_airplay(g_ctx.dnssd);
        dnssd_destroy(g_ctx.dnssd);
        g_ctx.dnssd = nullptr;
    }
    if (g_ctx.raop) {
        raop_stop_httpd(g_ctx.raop);
        raop_destroy(g_ctx.raop);
        g_ctx.raop = nullptr;
    }
    g_ctx.boundPort = 0;
    android_dnssd_set_callbacks(nullptr, nullptr);
}

#endif // HAVE_UXPLAY_CORE

} // namespace

extern "C" {

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeStart(
    JNIEnv *env,
    jobject thiz,
    jstring broadcastName,
    jstring deviceId,
    jint airplayPort,
    jint raopPort
) {
    std::lock_guard<std::mutex> lock(g_ctx.mutex);
    g_ctx.lastMirrorVideoPtsUs.store(0);
#ifdef HAVE_UXPLAY_CORE
    teardownNativeLocked();
#endif

    env->GetJavaVM(&g_ctx.vm);
    if (g_ctx.callbackObj != nullptr) {
        env->DeleteGlobalRef(g_ctx.callbackObj);
    }
    g_ctx.callbackObj = env->NewGlobalRef(thiz);

    jclass cls = env->GetObjectClass(thiz);
    g_ctx.onRegisterMdns = env->GetMethodID(cls, "onNativeRegisterMdns", "(Ljava/lang/String;Ljava/lang/String;I[B)Z");
    g_ctx.onUnregisterMdns = env->GetMethodID(cls, "onNativeUnregisterMdns", "(Ljava/lang/String;)V");
    g_ctx.onMirrorStart = env->GetMethodID(cls, "onNativeMirrorStart", "(Ljava/lang/String;)Z");
    g_ctx.onMirrorStartWithFormat = env->GetMethodID(cls, "onNativeMirrorStartWithFormat", "(Ljava/lang/String;ZII)Z");
    g_ctx.onVideoFormat = env->GetMethodID(cls, "onNativeVideoFormat", "(ZII)V");
    g_ctx.onVideoNal = env->GetMethodID(cls, "onNativeVideoNal", "([BJZZZ)V");
    g_ctx.onHlsUrl = env->GetMethodID(cls, "onNativeHlsUrl", "(Ljava/lang/String;Ljava/lang/String;D)Z");
    g_ctx.onHlsScrub = env->GetMethodID(cls, "onNativeHlsScrub", "(D)V");
    g_ctx.onHlsRate = env->GetMethodID(cls, "onNativeHlsRate", "(F)V");
    g_ctx.onHlsStop = env->GetMethodID(cls, "onNativeHlsStop", "()V");
    g_ctx.onRaopAudio = env->GetMethodID(cls, "onNativeRaopAudio", "(I[BJ)V");
    g_ctx.onAudioFlush = env->GetMethodID(cls, "onNativeAudioFlush", "()V");
    g_ctx.onAudioMetadata = env->GetMethodID(cls, "onNativeAudioMetadata", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)V");
    g_ctx.onSessionEnded = env->GetMethodID(cls, "onNativeSessionEnded", "(Ljava/lang/String;)V");
    env->DeleteLocalRef(cls);

    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        LOGE("UxPlayBridge JNI method lookup failed");
        return 0;
    }

    g_ctx.broadcastName = jstringToStd(env, broadcastName);
    if (g_ctx.broadcastName.empty()) g_ctx.broadcastName = "QuickScreen TV";
    g_ctx.deviceId = jstringToStd(env, deviceId);
    if (g_ctx.deviceId.empty()) g_ctx.deviceId = "quickscreen-tv-default";
    deriveHardwareAddress(g_ctx.deviceId, g_ctx.hwAddrBytes, g_ctx.hwAddrStr);

#ifdef HAVE_UXPLAY_CORE
    android_dnssd_callbacks_t dnssdCbs{};
    dnssdCbs.on_register_service = androidDnssdOnRegister;
    dnssdCbs.on_unregister_service = androidDnssdOnUnregister;
    android_dnssd_set_callbacks(&dnssdCbs, &g_ctx);

    g_ctx.dnssdPinPw = g_ctx.activePin.empty() ? 0 : 2;
    int dnssdErr = 0;
    g_ctx.dnssd = dnssd_init(
        g_ctx.broadcastName.c_str(),
        static_cast<int>(g_ctx.broadcastName.size()),
        reinterpret_cast<const char *>(g_ctx.hwAddrBytes),
        6,
        g_ctx.dnssdPinPw,
        &dnssdErr
    );
    if (!g_ctx.dnssd || dnssdErr != DNSSD_ERROR_NOERROR) {
        LOGE("dnssd_init failed: err=%d", dnssdErr);
        teardownNativeLocked();
        return 0;
    }
    configureDnssdFeatures(g_ctx.dnssd);

    raop_callbacks_t raopCbs = buildRaopCallbacks();
    if (!validateRaopCallbacks(raopCbs)) {
        LOGE("Aborting UxPlay startup because raop_callbacks_t validation failed");
        teardownNativeLocked();
        return 0;
    }

    g_ctx.raop = raop_init(&raopCbs);
    if (!g_ctx.raop) {
        LOGE("raop_init failed");
        teardownNativeLocked();
        return 0;
    }
    raop_set_log_callback(g_ctx.raop, uxplayLogCb, nullptr);
    raop_set_log_level(g_ctx.raop, LOGGER_INFO);

    if (raop_init2(g_ctx.raop, 1 /* nohold */, g_ctx.hwAddrStr.c_str(), "") != 0) {
        LOGE("raop_init2 failed");
        teardownNativeLocked();
        return 0;
    }

    raop_set_plist(g_ctx.raop, "width", 1920);
    raop_set_plist(g_ctx.raop, "height", 1080);
    raop_set_plist(g_ctx.raop, "refreshRate", 60);
    raop_set_plist(g_ctx.raop, "maxFPS", 60);
    raop_set_plist(g_ctx.raop, "hls", 1);
    raop_set_lang(g_ctx.raop, "zh-Hans:zh:en", "zh-Hans:zh:en", "zh-Hans:zh:en");

    // Attach dnssd before registering so raop_set_dnssd populates dnssd->pk!
    raop_set_dnssd(g_ctx.raop, g_ctx.dnssd);

    // Try requested raopPort (or airplayPort), falling back to ephemeral port 0 if busy
    unsigned short desiredPort = static_cast<unsigned short>(raopPort > 0 ? raopPort : (airplayPort > 0 ? airplayPort : 7000));
    unsigned short boundPort = desiredPort;
    int started = raop_start_httpd(g_ctx.raop, &boundPort);
    if (started <= 0) {
        LOGW("raop_start_httpd failed on port %u (rc=%d), retrying with ephemeral port", desiredPort, started);
        boundPort = 0;
        started = raop_start_httpd(g_ctx.raop, &boundPort);
    }
    if (started <= 0 || boundPort == 0) {
        LOGE("raop_start_httpd failed completely (rc=%d)", started);
        teardownNativeLocked();
        return 0;
    }

    raop_set_port(g_ctx.raop, boundPort);
    g_ctx.boundPort = boundPort;
    g_ctx.running.store(true);

    int raopReg = dnssd_register_raop(g_ctx.dnssd, boundPort);
    int airplayReg = dnssd_register_airplay(g_ctx.dnssd, boundPort);
    LOGI("UxPlay core started: name='%s', mac='%s', boundPort=%u, raopReg=%d, airplayReg=%d",
         g_ctx.broadcastName.c_str(), g_ctx.hwAddrStr.c_str(), boundPort, raopReg, airplayReg);

    return static_cast<jint>(boundPort);
#else
    (void)airplayPort;
    (void)raopPort;
    LOGE("UxPlay core was NOT compiled (HAVE_UXPLAY_CORE undefined)");
    return 0;
#endif
}

JNIEXPORT jboolean JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeUpdateBroadcastName(
    JNIEnv *env,
    jobject /*thiz*/,
    jstring newBroadcastName
) {
    std::lock_guard<std::mutex> lock(g_ctx.mutex);
    std::string nextName = jstringToStd(env, newBroadcastName);
    if (nextName.empty()) return JNI_FALSE;
    g_ctx.broadcastName = nextName;

#ifdef HAVE_UXPLAY_CORE
    return reinitAndRegisterDnssdLocked() ? JNI_TRUE : JNI_FALSE;
#else
    return JNI_FALSE;
#endif
}

JNIEXPORT jboolean JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeSetPin(
    JNIEnv *env,
    jobject /*thiz*/,
    jstring pinOrNull
) {
    std::lock_guard<std::mutex> lock(g_ctx.mutex);
    std::string nextPin = jstringToStd(env, pinOrNull);
    g_ctx.activePin = nextPin;
    unsigned char nextPinPw = g_ctx.activePin.empty() ? 0 : 2;
    bool modeChanged = (nextPinPw != g_ctx.dnssdPinPw);
    g_ctx.dnssdPinPw = nextPinPw;

    LOGI("UxPlay PIN updated (enabled=%d, len=%zu, modeChanged=%d)",
         g_ctx.activePin.empty() ? 0 : 1, g_ctx.activePin.size(), modeChanged ? 1 : 0);

#ifdef HAVE_UXPLAY_CORE
    if (modeChanged && g_ctx.raop && g_ctx.running.load() && g_ctx.boundPort != 0) {
        return reinitAndRegisterDnssdLocked() ? JNI_TRUE : JNI_FALSE;
    }
    return JNI_TRUE;
#else
    return JNI_FALSE;
#endif
}

JNIEXPORT jboolean JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeSelfTestCallbacks(
    JNIEnv * /*env*/,
    jobject /*thiz*/
) {
#ifdef HAVE_UXPLAY_CORE
    raop_callbacks_t cbs = buildRaopCallbacks();
    if (!validateRaopCallbacks(cbs)) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: callback validation failed");
        return JNI_FALSE;
    }

    // Exercise critical UxPlay callbacks that previously caused null-deref crashes (E1)
    double vol = cbs.audio_set_client_volume(cbs.cls);
    if (!std::isfinite(vol) || vol > 0.0 || vol < -144.0) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: invalid client volume %.3f", vol);
        return JNI_FALSE;
    }

    int64_t prevFeedback = g_ctx.lastFeedbackNs.load();
    cbs.conn_feedback(cbs.cls);
    int64_t nextFeedback = g_ctx.lastFeedbackNs.load();
    if (nextFeedback <= 0 || nextFeedback < prevFeedback) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: conn_feedback did not update timestamp");
        return JNI_FALSE;
    }

    bool prevPaused = g_ctx.videoPaused.load();
    cbs.video_pause(cbs.cls);
    bool pausedAfterPause = g_ctx.videoPaused.load();
    cbs.video_resume(cbs.cls);
    bool pausedAfterResume = g_ctx.videoPaused.load();
    g_ctx.videoPaused.store(prevPaused);
    if (!pausedAfterPause || pausedAfterResume) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: video_pause/resume state mismatch");
        return JNI_FALSE;
    }

    // Exercise passwd callback safely (without holding g_ctx.mutex)
    int pwLen = -999;
    const char *pw = cbs.passwd(cbs.cls, &pwLen);
    if (pwLen < 0 || (pwLen > 0 && pw == nullptr)) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: passwd callback returned invalid state (len=%d)", pwLen);
        return JNI_FALSE;
    }

    // Exercise auxiliary optional callbacks safely
    cbs.video_flush(cbs.cls);
    cbs.audio_stop_coverart_rendering(cbs.cls);
    const char *customProfile = nullptr;
    cbs.get_custom_profile(cbs.cls, &customProfile);
    if (!customProfile || std::strstr(customProfile, "VP9:0,0") == nullptr) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: get_custom_profile invalid (%s)",
             customProfile ? customProfile : "null");
        return JNI_FALSE;
    }

    // Verify unified CLOCK_REALTIME A/V timestamp mapping and minor backward jitter clamping
    const uint64_t baseNs = 1700000000000000000ULL;
    const int64_t videoPts1Us = resolveMirrorVideoPtsUs(baseNs, 0ULL, 0LL);
    const int64_t audioPts1Ms = resolveRaopAudioPtsMs(baseNs + 25000000ULL, 0ULL);
    const int64_t preservedDeltaMs = audioPts1Ms - (videoPts1Us / 1000LL);
    const int64_t videoJitterUs = resolveMirrorVideoPtsUs(baseNs - 5000000ULL, 0ULL, videoPts1Us);
    const int64_t videoLargeJumpUs = resolveMirrorVideoPtsUs(baseNs - 1000000000ULL, 0ULL, videoPts1Us);
    const int64_t videoFallbackUs = resolveMirrorVideoPtsUs(0ULL, baseNs + 50000000ULL, videoPts1Us);
    const int64_t audioFallbackMs = resolveRaopAudioPtsMs(0ULL, baseNs + 50000000ULL);
    if (preservedDeltaMs != 25LL ||
        videoJitterUs != videoPts1Us + 1LL ||
        videoLargeJumpUs != static_cast<int64_t>((baseNs - 1000000000ULL) / 1000ULL) ||
        videoFallbackUs != static_cast<int64_t>((baseNs + 50000000ULL) / 1000ULL) ||
        audioFallbackMs != static_cast<int64_t>((baseNs + 50000000ULL) / 1000000ULL)) {
        LOGE("UxPlay nativeSelfTestCallbacks FAILED: unified A/V clock self-test mismatch");
        return JNI_FALSE;
    }

    LOGI("UxPlay nativeSelfTestCallbacks PASSED (vol=%.2f dB, feedbackNs=%lld, pwLen=%d)",
         vol, static_cast<long long>(nextFeedback), pwLen);
    return JNI_TRUE;
#else
    LOGE("UxPlay nativeSelfTestCallbacks FAILED: HAVE_UXPLAY_CORE undefined");
    return JNI_FALSE;
#endif
}

JNIEXPORT void JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeDisconnectCurrent(
    JNIEnv *env,
    jobject /*thiz*/,
    jstring reason
) {
    std::lock_guard<std::mutex> lock(g_ctx.mutex);
    std::string reasonStr = jstringToStd(env, reason);
    LOGI("UxPlay disconnecting active sessions (reason='%s')", reasonStr.c_str());
    g_ctx.mirrorActive.store(false);
    g_ctx.lastMirrorVideoPtsUs.store(0);
#ifdef HAVE_UXPLAY_CORE
    if (g_ctx.raop) {
        raop_remove_known_connections(g_ctx.raop);
        raop_remove_hls_connections(g_ctx.raop);
    }
#endif
}

JNIEXPORT void JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeReportHlsPlayback(
    JNIEnv * /*env*/,
    jobject /*thiz*/,
    jboolean isPlaying,
    jdouble positionSec,
    jdouble durationSec
) {
    std::lock_guard<std::mutex> lock(g_ctx.hlsMutex);
    g_ctx.hlsPlayback.isPlaying = (isPlaying == JNI_TRUE);
    g_ctx.hlsPlayback.positionSec = positionSec;
    g_ctx.hlsPlayback.durationSec = durationSec;
}

JNIEXPORT void JNICALL
Java_com_quickscreen_tv_airplay_UxPlayBridge_nativeStop(
    JNIEnv *env,
    jobject /*thiz*/
) {
    std::lock_guard<std::mutex> lock(g_ctx.mutex);
#ifdef HAVE_UXPLAY_CORE
    teardownNativeLocked();
#else
    g_ctx.running.store(false);
#endif
    if (g_ctx.callbackObj != nullptr) {
        env->DeleteGlobalRef(g_ctx.callbackObj);
        g_ctx.callbackObj = nullptr;
    }
    LOGI("UxPlay JNI stopped cleanly");
}

} // extern "C"
