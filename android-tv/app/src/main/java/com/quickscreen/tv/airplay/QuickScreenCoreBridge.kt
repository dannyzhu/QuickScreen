package com.quickscreen.tv.airplay

import android.media.MediaFormat
import android.util.Log
import com.quickscreen.tv.config.DEFAULT_CONTROL_PORT
import com.quickscreen.tv.config.DEFAULT_MEDIA_PORT
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.media.DiagnosticDecodeWorker
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.nio.ByteBuffer
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.LockSupport

/**
 * Bidirectional JNI bridge for Engine B (Rust `quickscreen-core` receiver linked via `quickscreen_core.h`).
 *
 * Polls `qs_receiver_poll_event` on a dedicated daemon thread to drive [CastSessionCoordinator],
 * forwards video/audio frames into [LowLatencySurfaceDecoder] & [LowLatencyAudioSink],
 * supports live policy updates, force-disconnect, FORCE_IDR keyframe requests, port fallback,
 * TLS identity persistence, and race-free thread join teardown (S1/S4/S7).
 */
class QuickScreenCoreBridge(
    private val coordinator: CastSessionCoordinator,
    private val videoDecoder: LowLatencySurfaceDecoder,
    private val audioSink: LowLatencyAudioSink,
) {
    private val handleLock = Any()
    private val polling = AtomicBoolean(false)
    private val json = Json { ignoreUnknownKeys = true }

    @Volatile
    var nativeLoaded: Boolean = false
        private set

    @Volatile
    var isListening: Boolean = false
        private set

    @Volatile
    var boundTcpPort: Int = DEFAULT_CONTROL_PORT
        private set

    @Volatile
    var boundUdpPort: Int = DEFAULT_MEDIA_PORT
        private set

    @Volatile
    var certSha256: String? = null
        private set

    private var handlePtr: Long = 0L
    private var displayState: String? = null
    fun setDisplayPixels(w: Int, h: Int, hz: Int) {
        val json = """{"current":{"id":"tv","width":$w,"height":$h,"logicalWidth":$w,"logicalHeight":$h,"hz":$hz},"choices":[]}"""
        synchronized(handleLock) {
            if (json == displayState) return
            displayState = json
            if (nativeLoaded && handlePtr != 0L) nativeSetDisplayState(handlePtr, json)
        }
    }

    private var cachedSupportedCodecs: List<String> = listOf("h265", "h264")
    private var eventThread: Thread? = null
    private var videoThread: Thread? = null
    @Volatile private var audioThread: Thread? = null
    private var diagnosticWorker: DiagnosticDecodeWorker? = null

    @Volatile
    var diagnosticsAvailable: Boolean? = null
        private set

    @Volatile
    internal var forceDisconnectHookForTest: (() -> Boolean)? = null

    @Volatile
    internal var setSupportedCodecsHookForTest: ((String) -> Int)? = null

    internal fun cachedSupportedCodecsForTest(): List<String> = synchronized(handleLock) {
        cachedSupportedCodecs
    }

    init {
        videoDecoder.directAudioPositionMs = audioSink::directPositionMs
        nativeLoaded = runCatching {
            System.loadLibrary("quickscreen_jni")
            true
        }.getOrElse {
            Log.w(TAG, "libquickscreen_jni unavailable: ${it.message}")
            false
        }
    }

    /**
     * Starts the Rust Direct receiver, falling back across `baseTcpPort..(baseTcpPort + 10)` if busy.
     */
    fun startReceiverWithFallback(
        bindIp: String = "0.0.0.0",
        baseTcpPort: Int = DEFAULT_CONTROL_PORT,
        pinOrNull: String? = null,
        preemptionPolicy: Int = 0,
        tlsCertFile: File? = null,
        tlsKeyFile: File? = null,
        deviceId: String,
    ): Boolean {
        if (!nativeLoaded) return false
        stopReceiver()

        tlsCertFile?.parentFile?.mkdirs()
        tlsKeyFile?.parentFile?.mkdirs()
        val certPath = tlsCertFile?.absolutePath
        val keyPath = tlsKeyFile?.absolutePath

        var ptr = 0L
        val outPorts = IntArray(2)
        for (offset in 0..10) {
            val candidateTcp = baseTcpPort + offset
            val candidateUdp = if (offset == 0) DEFAULT_MEDIA_PORT else candidateTcp + 1
            ptr = nativeReceiverStartWithTls(
                bindIp = bindIp,
                tcpPort = candidateTcp,
                udpPort = candidateUdp,
                pinOrNull = pinOrNull,
                preemptionPolicy = preemptionPolicy,
                certPemPathOrNull = certPath,
                keyPemPathOrNull = keyPath,
                outBoundPorts = outPorts,
            )
            if (ptr != 0L) {
                boundTcpPort = outPorts[0].takeIf { it > 0 } ?: candidateTcp
                boundUdpPort = outPorts[1].takeIf { it > 0 } ?: candidateUdp
                break
            }
            Log.w(TAG, "QuickScreen Direct port $candidateTcp unavailable, trying next")
        }

        if (ptr == 0L) {
            isListening = false
            return false
        }

        synchronized(handleLock) {
            handlePtr = ptr
            displayState?.let { nativeSetDisplayState(ptr, it) }
            diagnosticsAvailable = if (nativeSetDiagnosticId(ptr, deviceId) == 0) false else null
            if (diagnosticsAvailable != null) {
                val active = ptr
                diagnosticWorker = DiagnosticDecodeWorker(
                    poll = { buffer, id -> nativePollDiagnosticFrame(active, buffer, id) },
                    report = { run, count, us, hw -> nativeReportDiagnosticDecode(active, run, count, us, hw) },
                )
            }
            val codecsCsv = cachedSupportedCodecs.joinToString(",")
            if (codecsCsv.isNotBlank()) {
                val rc = nativeSetSupportedCodecs(ptr, codecsCsv)
                if (rc != 0) {
                    Log.w(TAG, "nativeSetSupportedCodecs('$codecsCsv') returned $rc")
                }
            }
        }
        certSha256 = nativeGetCertSha256(ptr)
        isListening = true
        polling.set(true)

        eventThread = Thread({
            var nextReport = 0L
            while (polling.get() && !Thread.currentThread().isInterrupted) {
                val activePtr = synchronized(handleLock) { handlePtr }
                if (activePtr == 0L) break
                val timing = videoDecoder.timing
                if (timing != null && System.nanoTime() >= nextReport) {
                    nextReport = System.nanoTime() + 250_000_000L
                    val session = coordinator.state.value
                    if (session.state == CastState.CASTING_QSD && session.sessionId != null) {
                        runCatching {
                            val sample = timing.snapshot(videoDecoder.snapshotStats())
                            nativeUpdateDecoderSample(activePtr, session.sessionId.orEmpty(), sample.toString())
                        }
                    }
                }
                val eventJson = nativePollEvent(activePtr, 100) ?: continue
                handleReceiverEventJson(eventJson)
            }
        }, "qs-core-event-poll").apply {
            isDaemon = true
            start()
        }

        videoThread = Thread({
            val meta = LongArray(4)
            while (polling.get() && !Thread.currentThread().isInterrupted) {
                val activePtr = synchronized(handleLock) { handlePtr }
                if (activePtr == 0L) break
                val frame = nativePollVideoFrame(activePtr, 50, meta) ?: continue
                val curState = coordinator.state.value.state
                if (curState != CastState.CASTING_QSD && curState != CastState.RECONNECT_GRACE) {
                    continue
                }
                val ptsUs = meta[1] * 1_000L
                val isKey = meta[2] != 0L
                val isConfig = meta[3] != 0L
                if (!isConfig) videoDecoder.timing?.arrive(meta[0], ptsUs, keyframe = isKey)
                videoDecoder.submitAnnexBFrame(
                    nalBytes = frame,
                    ptsUs = ptsUs,
                    isCodecConfig = isConfig,
                    isKeyFrame = isKey,
                )
            }
        }, "qs-core-video-poll").apply {
            isDaemon = true
            start()
        }

        audioThread = Thread({
            runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO) }
            val pts = LongArray(1)
            while (polling.get() && !Thread.currentThread().isInterrupted) {
                val activePtr = synchronized(handleLock) { handlePtr }
                if (activePtr == 0L) break
                // Capture the output before polling. Never route an in-flight
                // packet to a replacement stream, even with a reused session ID.
                val stream = audioSink.direct
                if (stream == null) {
                    // Do not spin at audio priority while idle or consume the
                    // first packets before session_started has opened the sink.
                    LockSupport.park()
                    continue
                }
                val audio = nativePollAudioFrame(activePtr, 50, pts) ?: continue
                val state = coordinator.state.value
                if (!polling.get() || state.state != CastState.CASTING_QSD || !state.audioEnabled ||
                    state.sessionId != stream.session || stream !== audioSink.direct) continue
                try {
                    stream.enqueue(audio, pts[0])
                } catch (_: InterruptedException) {
                    break
                } catch (_: IllegalStateException) {
                    // stop() can interrupt an AudioTrack write during handoff.
                    if (!stream.closed) Log.w(TAG, "Direct audio output unavailable")
                }
            }
        }, "qs-core-audio-poll").apply {
            isDaemon = true
        }
        audioThread?.start()

        Log.i(TAG, "QuickScreen Direct started on TCP=$boundTcpPort UDP=$boundUdpPort cert=${certSha256?.take(12)}")
        return true
    }

    fun updatePolicy(pinOrNull: String?, preemptionPolicy: Int): Boolean {
        if (!nativeLoaded) return false
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return false
        val rc = nativeUpdatePolicy(activePtr, pinOrNull, preemptionPolicy)
        return rc == 0
    }

    fun setSupportedCodecs(codecs: List<String>): Boolean {
        val normalized = codecs
            .mapNotNull { it.trim().lowercase(Locale.US).takeIf { codec -> codec.isNotEmpty() } }
            .distinct()
        if (normalized.isEmpty()) return false
        val csv = normalized.joinToString(",")
        synchronized(handleLock) {
            cachedSupportedCodecs = normalized
            setSupportedCodecsHookForTest?.let { return it.invoke(csv) == 0 }
            if (!nativeLoaded || handlePtr == 0L) return false
            return nativeSetSupportedCodecs(handlePtr, csv) == 0
        }
    }

    fun setExternalBusy(casterName: String?): Boolean {
        if (!nativeLoaded) return false
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return false
        val rc = nativeSetExternalBusy(activePtr, casterName?.takeIf { it.isNotBlank() })
        return rc == 0
    }

    fun preemptActive(byClientName: String): Boolean {
        if (!nativeLoaded) return false
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return false
        val rc = nativePreemptActive(activePtr, byClientName.ifBlank { "AirPlay" })
        return rc == 0
    }

    fun forceDisconnect(): Boolean {
        forceDisconnectHookForTest?.let { return it.invoke() }
        if (!nativeLoaded) return false
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return false
        val rc = nativeForceDisconnect(activePtr)
        return rc == 0
    }

    fun requestKeyframe(): Boolean {
        if (!nativeLoaded) return false
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return false
        val rc = nativeRequestKeyframe(activePtr)
        return rc == 0
    }

    fun getSessionStatsJson(): String? {
        if (!nativeLoaded) return null
        val activePtr = synchronized(handleLock) { handlePtr }
        if (activePtr == 0L) return null
        return runCatching { nativeGetStatsJson(activePtr) }.getOrNull()
    }

    fun setDiagnosticsEnabled(enabled: Boolean) {
        synchronized(handleLock) {
            if (!isListening || handlePtr == 0L || diagnosticsAvailable == null) return
            val allow = enabled && coordinator.state.value.state == CastState.IDLE
            if (diagnosticsAvailable == allow) return
            val ptr = handlePtr
            val ok = nativeEnableDiagnostics(ptr, allow) == 0
            diagnosticsAvailable = ok && allow
            diagnosticWorker?.enable(ok && allow)
        }
    }

    /**
     * S7: Stop polling, signal Rust receiver shutdown (waking blocked polls),
     * and cleanly join all poll threads before returning.
     */
    fun stopReceiver() {
        polling.set(false)
        isListening = false
        audioSink.stopDirect()

        val ptrToStop: Long
        val eThread: Thread?
        val vThread: Thread?
        val aThread: Thread?
        val diagnostics: DiagnosticDecodeWorker?
        synchronized(handleLock) {
            ptrToStop = handlePtr
            handlePtr = 0L
            eThread = eventThread
            vThread = videoThread
            diagnostics = diagnosticWorker
            diagnosticWorker = null
            diagnosticsAvailable = null
            aThread = audioThread
            eventThread = null
            videoThread = null
            audioThread = null
        }

        diagnostics?.close()
        if (nativeLoaded && ptrToStop != 0L) {
            nativeReceiverStop(ptrToStop)
        }

        val current = Thread.currentThread()
        listOfNotNull(eThread, vThread, aThread).forEach { thread ->
            thread.interrupt()
            if (thread !== current) {
                runCatching { thread.join(1_500L) }
            }
        }
        audioSink.stopDirect()
    }

    private fun syncAudio() {
        val state = coordinator.state.value
        val session = state.sessionId
        if (state.state != CastState.CASTING_QSD || session == null || !state.audioEnabled) {
            audioSink.stopDirect()
            return
        }
        try {
            audioSink.startDirect(session)
            LockSupport.unpark(audioThread)
        } catch (_: RuntimeException) {
            // A missing output device must not kill the event thread.
            Log.w(TAG, "Could not open Direct audio")
        }
    }

    internal fun handleReceiverEventJson(rawJson: String) {
        val obj = runCatching { json.parseToJsonElement(rawJson).jsonObject }.getOrNull() ?: return
        val type = obj["type"]?.jsonPrimitive?.content ?: return
        when (type) {
            "session_started" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                val clientName = obj["client_name"]?.jsonPrimitive?.content ?: "Desktop"
                val codec = obj["selected_codec"]?.jsonPrimitive?.content ?: "h265"
                val mode = obj["mode"]?.jsonPrimitive?.content ?: "mirror"
                val width = obj["width"]?.jsonPrimitive?.intOrNull ?: 1920
                val height = obj["height"]?.jsonPrimitive?.intOrNull ?: 1080
                val fps = obj["fps"]?.jsonPrimitive?.intOrNull ?: 60
                val audioEnabled = obj["audio_enabled"]?.jsonPrimitive?.booleanOrNull ?: true

                // E2: Arbitrate cross-engine admission FIRST before touching shared videoDecoder or audioSink!
                val admitted = coordinator.onExternalQsdStarted(
                    sessionId = sessionId,
                    clientName = clientName,
                    codec = codec,
                    mode = mode,
                    width = width,
                    height = height,
                    fps = fps,
                    audioEnabled = audioEnabled,
                )
                if (!admitted) {
                    Log.w(TAG, "Direct session rejected by coordinator")
                    forceDisconnect()
                    return
                }

                syncAudio()
                videoDecoder.clearCachedCsd()
                val mime = if (codec.equals("h264", ignoreCase = true) || codec.equals("avc", ignoreCase = true)) {
                    MediaFormat.MIMETYPE_VIDEO_AVC
                } else {
                    MediaFormat.MIMETYPE_VIDEO_HEVC
                }
                videoDecoder.updateStreamFormat(mime, width, height)
            }

            "mode_switched" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                val mode = obj["mode"]?.jsonPrimitive?.content ?: "mirror"
                val width = obj["width"]?.jsonPrimitive?.intOrNull ?: 1920
                val height = obj["height"]?.jsonPrimitive?.intOrNull ?: 1080
                val fps = obj["fps"]?.jsonPrimitive?.intOrNull ?: 60
                val codec = coordinator.state.value.videoCodec
                val mime = if (codec.equals("h264", ignoreCase = true) || codec.equals("avc", ignoreCase = true)) {
                    MediaFormat.MIMETYPE_VIDEO_AVC
                } else {
                    MediaFormat.MIMETYPE_VIDEO_HEVC
                }
                if (coordinator.onExternalQsdModeSwitched(sessionId, mode, width, height, fps)) {
                    videoDecoder.clearCachedCsd()
                    videoDecoder.updateStreamFormat(mime, width, height)
                    requestKeyframe()
                }
            }

            "audio_changed" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                val enabled = obj["enabled"]?.jsonPrimitive?.booleanOrNull ?: return
                if (coordinator.onExternalQsdAudioChanged(sessionId, enabled)) {
                    syncAudio()
                }
            }

            "grace_started" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                val remaining = obj["grace_period_sec"]?.jsonPrimitive?.intOrNull ?: 15
                if (coordinator.onExternalQsdGraceStarted(sessionId, remaining)) syncAudio()
            }

            "session_resumed" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                if (coordinator.onExternalQsdResumed(sessionId)) {
                    syncAudio()
                    requestKeyframe()
                }
            }

            "session_ended" -> {
                val sessionId = obj["session_id"]?.jsonPrimitive?.content ?: return
                val reason = obj["reason"]?.jsonPrimitive?.content ?: "client_bye"
                if (coordinator.onExternalQsdEnded(sessionId, reason)) {
                    audioSink.stopDirect()
                    videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
                }
            }
        }
    }

    private external fun nativeReceiverStartWithTls(
        bindIp: String,
        tcpPort: Int,
        udpPort: Int,
        pinOrNull: String?,
        preemptionPolicy: Int,
        certPemPathOrNull: String?,
        keyPemPathOrNull: String?,
        outBoundPorts: IntArray,
    ): Long

    private external fun nativeGetCertSha256(handlePtr: Long): String?
    private external fun nativeGetStatsJson(handlePtr: Long): String?
    private external fun nativeSetDiagnosticId(handlePtr: Long, deviceId: String): Int
    private external fun nativeEnableDiagnostics(handlePtr: Long, enabled: Boolean): Int
    private external fun nativePollDiagnosticFrame(handlePtr: Long, out: ByteBuffer, runId: LongArray): Int
    private external fun nativeReportDiagnosticDecode(handlePtr: Long, runId: Long, frames: Int, totalUs: Long, hardware: Int): Int
    private external fun nativePollEvent(handlePtr: Long, timeoutMs: Int): String?
    private external fun nativePollVideoFrame(handlePtr: Long, timeoutMs: Int, outMeta: LongArray): ByteArray?
    private external fun nativePollAudioFrame(handlePtr: Long, timeoutMs: Int, outPtsMs: LongArray): ByteArray?
    private external fun nativeUpdatePolicy(handlePtr: Long, pinOrNull: String?, preemptionPolicy: Int): Int
    private external fun nativeSetDisplayState(handle: Long, json: String): Int
    private external fun nativeSetSupportedCodecs(handle: Long, codecsCsv: String): Int
    private external fun nativeSetExternalBusy(handlePtr: Long, casterNameOrNull: String?): Int
    private external fun nativePreemptActive(handlePtr: Long, byClientName: String): Int
    private external fun nativeForceDisconnect(handlePtr: Long): Int
    private external fun nativeUpdateDecoderSample(handlePtr: Long, sessionId: String, json: String): Int
    private external fun nativeRequestKeyframe(handlePtr: Long): Int
    private external fun nativeReceiverStop(handlePtr: Long)
    private external fun nativeEncodeQuickCode(ipv4: String, port: Int): String?

    companion object {
        private const val TAG = "QuickScreenCoreBridge"
    }
}
