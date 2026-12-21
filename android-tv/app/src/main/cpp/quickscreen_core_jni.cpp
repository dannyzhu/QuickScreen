#include <jni.h>
#include <android/log.h>
#include <cstdint>
#include <cstring>
#include <string>

#include "quickscreen_core.h"

#define LOG_TAG "QuickScreenCoreJNI"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

std::string jstringToStd(JNIEnv *env, jstring jstr) {
    if (!jstr) return {};
    const char *chars = env->GetStringUTFChars(jstr, nullptr);
    if (!chars) return {};
    std::string out(chars);
    env->ReleaseStringUTFChars(jstr, chars);
    return out;
}

} // namespace

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeReceiverStartWithTls(
    JNIEnv *env,
    jobject /*thiz*/,
    jstring bindIp,
    jint tcpPort,
    jint udpPort,
    jstring pinOrNull,
    jint preemptionPolicy,
    jstring certPemPathOrNull,
    jstring keyPemPathOrNull,
    jintArray outBoundPorts
) {
#ifdef HAVE_QUICKSCREEN_CORE
    std::string ip = jstringToStd(env, bindIp);
    std::string pin = jstringToStd(env, pinOrNull);
    std::string certPath = jstringToStd(env, certPemPathOrNull);
    std::string keyPath = jstringToStd(env, keyPemPathOrNull);

    const char *pinPtr = (pinOrNull && !pin.empty()) ? pin.c_str() : nullptr;
    const char *certPtr = (certPemPathOrNull && !certPath.empty()) ? certPath.c_str() : nullptr;
    const char *keyPtr = (keyPemPathOrNull && !keyPath.empty()) ? keyPath.c_str() : nullptr;

    uint16_t boundTcp = 0;
    uint16_t boundUdp = 0;
    QsReceiverHandle *handle = qs_receiver_start_with_tls(
        ip.c_str(),
        static_cast<uint16_t>(tcpPort),
        static_cast<uint16_t>(udpPort),
        pinPtr,
        static_cast<uint8_t>(preemptionPolicy),
        certPtr,
        keyPtr,
        &boundTcp,
        &boundUdp
    );
    if (!handle) {
        LOGE("qs_receiver_start_with_tls failed on %s:%d", ip.c_str(), tcpPort);
        return 0L;
    }

    if (outBoundPorts && env->GetArrayLength(outBoundPorts) >= 2) {
        jint ports[2] = { static_cast<jint>(boundTcp), static_cast<jint>(boundUdp) };
        env->SetIntArrayRegion(outBoundPorts, 0, 2, ports);
    }

    LOGI("qs_receiver_start_with_tls bound TCP=%u UDP=%u", boundTcp, boundUdp);
    return reinterpret_cast<jlong>(handle);
#else
    (void)env;
    (void)bindIp;
    (void)tcpPort;
    (void)udpPort;
    (void)pinOrNull;
    (void)preemptionPolicy;
    (void)certPemPathOrNull;
    (void)keyPemPathOrNull;
    (void)outBoundPorts;
    return 0L;
#endif
}

JNIEXPORT jstring JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeGetCertSha256(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return nullptr;
    char buf[96] = {0};
    int32_t rc = qs_receiver_get_cert_sha256(handle, buf, sizeof(buf));
    if (rc != QS_OK) return nullptr;
    return env->NewStringUTF(buf);
#else
    (void)env;
    (void)handlePtr;
    return nullptr;
#endif
}

JNIEXPORT jstring JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeGetStatsJson(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return nullptr;
    char buf[8192] = {0};
    int32_t rc = qs_receiver_get_stats_json(handle, buf, sizeof(buf));
    if (rc == 1) {
        return env->NewStringUTF(buf);
    }
    return nullptr;
#else
    (void)env;
    (void)handlePtr;
    return nullptr;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeSetDiagnosticId(
    JNIEnv *env, jobject, jlong handlePtr, jstring deviceId
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    const auto id = jstringToStd(env, deviceId);
    if (!handle || id.empty()) return -1;
    return qs_receiver_set_diagnostic_id(handle, id.c_str());
#else
    (void)env; (void)handlePtr; (void)deviceId;
    return -1;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeEnableDiagnostics(
    JNIEnv *, jobject, jlong handlePtr, jboolean enabled
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    return handle ? qs_receiver_enable_diagnostics(handle, enabled ? 1 : 0) : -1;
#else
    (void)handlePtr; (void)enabled;
    return -1;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativePollDiagnosticFrame(
    JNIEnv *env, jobject, jlong handlePtr, jobject out, jlongArray runId
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle || !out || !runId || env->GetArrayLength(runId) < 1) return -1;
    auto *buffer = static_cast<uint8_t *>(env->GetDirectBufferAddress(out));
    const jlong capacity = env->GetDirectBufferCapacity(out);
    if (!buffer || capacity <= 0 || capacity > 1024 * 1024) return -1;
    uint64_t id = 0;
    const int32_t result = qs_receiver_poll_diagnostic_frame(handle, &id, buffer, static_cast<size_t>(capacity));
    if (result > capacity) return -2;
    // -3 is a run-specific end of input. Preserve both the status and the run ID.
    if (result > 0 || result == -3) {
        const auto value = static_cast<jlong>(id);
        env->SetLongArrayRegion(runId, 0, 1, &value);
    }
    return result;
#else
    (void)env; (void)handlePtr; (void)out; (void)runId;
    return -1;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeReportDiagnosticDecode(
    JNIEnv *, jobject, jlong handlePtr, jlong runId, jint frames, jlong totalUs, jint hardware
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle || frames <= 0 || totalUs < 0) return -1;
    return qs_receiver_report_diagnostic_decode(handle, static_cast<uint64_t>(runId),
        static_cast<uint32_t>(frames), static_cast<uint64_t>(totalUs), hardware);
#else
    (void)handlePtr; (void)runId; (void)frames; (void)totalUs; (void)hardware;
    return -1;
#endif
}

JNIEXPORT jstring JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativePollEvent(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jint timeoutMs
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return nullptr;

    char buf[2048] = {0};
    int32_t rc = qs_receiver_poll_event(handle, static_cast<uint32_t>(timeoutMs), buf, sizeof(buf));
    if (rc == 1) {
        return env->NewStringUTF(buf);
    }
    return nullptr;
#else
    (void)env;
    (void)handlePtr;
    (void)timeoutMs;
    return nullptr;
#endif
}

JNIEXPORT jbyteArray JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativePollVideoFrame(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jint timeoutMs,
    jlongArray outMeta
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return nullptr;

    QsMediaFrame frame{};
    int32_t rc = qs_receiver_poll_video_frame(handle, static_cast<uint32_t>(timeoutMs), &frame);
    if (rc != 1) {
        return nullptr;
    }
    if (!frame.data || frame.data_len == 0) {
        if (frame.data) {
            qs_bytes_free(frame.data, frame.data_len);
        }
        return nullptr;
    }

    if (outMeta && env->GetArrayLength(outMeta) >= 4) {
        jlong meta[4] = {
            static_cast<jlong>(frame.frame_id),
            static_cast<jlong>(frame.pts_ms),
            static_cast<jlong>(frame.is_keyframe),
            static_cast<jlong>(frame.is_codec_config),
        };
        env->SetLongArrayRegion(outMeta, 0, 4, meta);
    }

    jbyteArray arr = env->NewByteArray(static_cast<jsize>(frame.data_len));
    if (arr) {
        env->SetByteArrayRegion(arr, 0, static_cast<jsize>(frame.data_len), reinterpret_cast<const jbyte *>(frame.data));
    }
    qs_bytes_free(frame.data, frame.data_len);
    return arr;
#else
    (void)env;
    (void)handlePtr;
    (void)timeoutMs;
    (void)outMeta;
    return nullptr;
#endif
}

JNIEXPORT jbyteArray JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativePollAudioFrame(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jint timeoutMs,
    jlongArray outPtsMs
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return nullptr;

    QsMediaFrame frame{};
    int32_t rc = qs_receiver_poll_audio_frame(handle, static_cast<uint32_t>(timeoutMs), &frame);
    if (rc != 1) {
        return nullptr;
    }
    if (!frame.data || frame.data_len == 0) {
        if (frame.data) {
            qs_bytes_free(frame.data, frame.data_len);
        }
        return nullptr;
    }

    if (outPtsMs && env->GetArrayLength(outPtsMs) >= 1) {
        jlong pts = static_cast<jlong>(frame.pts_ms);
        env->SetLongArrayRegion(outPtsMs, 0, 1, &pts);
    }

    jbyteArray arr = env->NewByteArray(static_cast<jsize>(frame.data_len));
    if (arr) {
        env->SetByteArrayRegion(arr, 0, static_cast<jsize>(frame.data_len), reinterpret_cast<const jbyte *>(frame.data));
    }
    qs_bytes_free(frame.data, frame.data_len);
    return arr;
#else
    (void)env;
    (void)handlePtr;
    (void)timeoutMs;
    (void)outPtsMs;
    return nullptr;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeUpdatePolicy(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jstring pinOrNull,
    jint preemptionPolicy
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    std::string pin = jstringToStd(env, pinOrNull);
    const char *pinPtr = (pinOrNull && !pin.empty()) ? pin.c_str() : nullptr;
    return qs_receiver_update_policy(handle, pinPtr, static_cast<uint8_t>(preemptionPolicy));
#else
    (void)env;
    (void)handlePtr;
    (void)pinOrNull;
    (void)preemptionPolicy;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeSetDisplayState(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jstring stateJson
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    if (!stateJson) return QS_ERR_NULL_ARG;
    std::string json = jstringToStd(env, stateJson);
    if (json.empty()) return QS_ERR_INVALID_INPUT;
    return qs_receiver_set_display_state(handle, json.c_str());
#else
    (void)env;
    (void)handlePtr;
    (void)stateJson;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeSetSupportedCodecs(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jstring codecsCsv
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    if (!codecsCsv) return QS_ERR_NULL_ARG;
    std::string csv = jstringToStd(env, codecsCsv);
    if (csv.empty()) return QS_ERR_INVALID_INPUT;
    return qs_receiver_set_supported_codecs(handle, csv.c_str());
#else
    (void)env;
    (void)handlePtr;
    (void)codecsCsv;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeSetExternalBusy(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jstring casterNameOrNull
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    std::string caster = jstringToStd(env, casterNameOrNull);
    const char *casterPtr = (casterNameOrNull && !caster.empty()) ? caster.c_str() : nullptr;
    return qs_receiver_set_external_busy(handle, casterPtr);
#else
    (void)env;
    (void)handlePtr;
    (void)casterNameOrNull;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativePreemptActive(
    JNIEnv *env,
    jobject /*thiz*/,
    jlong handlePtr,
    jstring byClientName
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    std::string byClient = jstringToStd(env, byClientName);
    if (byClient.empty()) {
        byClient = "AirPlay";
    }
    return qs_receiver_preempt_active(handle, byClient.c_str());
#else
    (void)env;
    (void)handlePtr;
    (void)byClientName;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeForceDisconnect(
    JNIEnv * /*env*/,
    jobject /*thiz*/,
    jlong handlePtr
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    return qs_receiver_force_disconnect(handle);
#else
    (void)handlePtr;
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeUpdateDecoderSample(
    JNIEnv *env, jobject, jlong handlePtr, jstring session, jstring json
) {
#if defined(HAVE_QUICKSCREEN_CORE) && !defined(NDEBUG)
    return qs_receiver_update_decoder_sample(
        reinterpret_cast<QsReceiverHandle *>(handlePtr),
        jstringToStd(env, session).c_str(), jstringToStd(env, json).c_str());
#else
    return QS_ERR_IO;
#endif
}

JNIEXPORT jint JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeRequestKeyframe(
    JNIEnv * /*env*/,
    jobject /*thiz*/,
    jlong handlePtr
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (!handle) return QS_ERR_NULL_ARG;
    return qs_receiver_request_keyframe(handle);
#else
    (void)handlePtr;
    return QS_ERR_IO;
#endif
}

JNIEXPORT void JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeReceiverStop(
    JNIEnv * /*env*/,
    jobject /*thiz*/,
    jlong handlePtr
) {
#ifdef HAVE_QUICKSCREEN_CORE
    auto *handle = reinterpret_cast<QsReceiverHandle *>(handlePtr);
    if (handle) {
        qs_receiver_stop(handle);
    }
#else
    (void)handlePtr;
#endif
}

JNIEXPORT jstring JNICALL
Java_com_quickscreen_tv_airplay_QuickScreenCoreBridge_nativeEncodeQuickCode(
    JNIEnv *env,
    jobject /*thiz*/,
    jstring ipv4,
    jint port
) {
#ifdef HAVE_QUICKSCREEN_CORE
    std::string ip = jstringToStd(env, ipv4);
    char out[16] = {0};
    int32_t rc = qs_quick_code_encode(ip.c_str(), static_cast<uint16_t>(port), out, sizeof(out));
    if (rc != QS_OK) return nullptr;
    return env->NewStringUTF(out);
#else
    (void)env;
    (void)ipv4;
    (void)port;
    return nullptr;
#endif
}

} // extern "C"
