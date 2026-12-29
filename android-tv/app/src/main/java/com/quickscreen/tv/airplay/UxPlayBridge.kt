package com.quickscreen.tv.airplay

import android.media.MediaFormat
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log
import com.quickscreen.tv.service.TvServicePublisher
import com.quickscreen.tv.service.DiscoveryEndpoint
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.SessionAdmission
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import com.quickscreen.tv.media.RaopAudioDecoder
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.nio.charset.StandardCharsets
import java.util.Locale

data class AirPlayClientDiagnostics(
    val clientName: String = "",
    val clientIp: String = "",
    val clientModel: String = "",
    val platformLabel: String = "Apple AirPlay",
    val rxVideoBytes: Long = 0L,
    val rxVideoFrames: Long = 0L,
    val rxAudioBytes: Long = 0L,
)

internal fun inferApplePlatformLabel(model: String?): String {
    val clean = model?.trim().orEmpty()
    if (clean.isEmpty()) return "Apple AirPlay"
    val lower = clean.lowercase(Locale.US)
    return when {
        lower.startsWith("iphone") -> "iOS ($clean)"
        lower.startsWith("ipad") -> "iPadOS ($clean)"
        lower.startsWith("mac") || lower.startsWith("imac") -> "macOS ($clean)"
        lower.startsWith("ipod") -> "iOS ($clean)"
        else -> "Apple ($clean)"
    }
}

data class AirPlayAvailability(
    val nativeLoaded: Boolean = false,
    val listening: Boolean = false,
    val listeningPort: Int = 0,
    val airplayMdnsPublished: Boolean = false,
    val raopMdnsPublished: Boolean = false,
) {
    val mdnsPublished: Boolean
        get() = airplayMdnsPublished && raopMdnsPublished
}

data class PendingHlsTransportState(
    val sessionId: String,
    val desiredRate: Float? = null,
    val scrubPositionMs: Long? = null,
)

sealed interface HlsRemoteCommand {
    val sessionId: String
    val sourceMode: String

    data class Scrub(
        val positionMs: Long,
        override val sessionId: String,
        override val sourceMode: String = "airplay_video",
    ) : HlsRemoteCommand

    data class SetRate(
        val rate: Float,
        override val sessionId: String,
        override val sourceMode: String = "airplay_video",
    ) : HlsRemoteCommand

    data class SetVolume(
        val volumePercent: Int,
        override val sessionId: String,
        override val sourceMode: String = "airplay_video",
    ) : HlsRemoteCommand

    data class SetMuted(
        val muted: Boolean,
        override val sessionId: String,
        override val sourceMode: String = "airplay_video",
    ) : HlsRemoteCommand

    data class Stop(
        override val sessionId: String,
        override val sourceMode: String = "airplay_video",
    ) : HlsRemoteCommand
}

/**
 * JNI bridge for Engine A (Vendored UxPlay AirPlay Mirror, HLS /play Video, and RAOP Audio).
 *
 * Bridges real UxPlay C core DNS-SD registration into Android [NsdManager], enforces session ID
 * ownership so stale AirPlay callbacks never disrupt a newer session, decodes RAOP audio via
 * [RaopAudioDecoder], and exposes real 3-stage availability (`nativeLoaded`, `listening`, `mdnsPublished`).
 */
class UxPlayBridge(
    private val coordinator: CastSessionCoordinator,
    private val videoDecoder: LowLatencySurfaceDecoder,
    private val audioSink: LowLatencyAudioSink,
    private val nsdManager: TvServicePublisher?,
    private val onHlsUrlRequested: (url: String, startPositionSec: Double) -> Unit,
    private val onAvailabilityChanged: (AirPlayAvailability) -> Unit = {},
) {
    private val sessionLock = Any()
    private val mdnsLock = Any()
    private var latestAudioStreamId = 0L
    private var retiredAudioStreamId = 0L
    private var ownedMediaId = 0L
    private var retiredMediaId = 0L
    private var lastAudioPacketNanos = 0L
    private val raopAudioDecoder = RaopAudioDecoder(audioSink)
    private val mdnsRetries = mutableMapOf<String, Runnable>()
    private val mdnsHandler by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }
    private data class Advertisement(val name: String, val port: Int, val txt: ByteArray?)
    private val advertisements = mutableMapOf<String, Advertisement>()
    private val publishedNames = mutableMapOf<String, String>()
    private val registeredListeners = mutableMapOf<String, NsdManager.RegistrationListener>()

    @Volatile
    private var ownedSessionId: String? = null

    @Volatile
    private var ownedSessionMode: CastState? = null

    private var pendingHlsTransport: PendingHlsTransportState? = null

    @Volatile
    private var currentVideoMime: String = MediaFormat.MIMETYPE_VIDEO_AVC

    val activeVideoMime: String
        get() = currentVideoMime

    @Volatile
    private var lastAdvertisedBroadcastName: String? = null

    @Volatile
    internal var updateBroadcastNameHookForTest: ((String) -> Boolean)? = null

    private val _availability = MutableStateFlow(AirPlayAvailability())
    val availability: StateFlow<AirPlayAvailability> = _availability.asStateFlow()

    private val _hlsCommands = MutableSharedFlow<HlsRemoteCommand>(extraBufferCapacity = 16)
    val hlsCommands: SharedFlow<HlsRemoteCommand> = _hlsCommands.asSharedFlow()

    private var nativeLoaded = false
    private val diagJson = Json { ignoreUnknownKeys = true }

    fun getDiagnosticsSnapshot(): AirPlayClientDiagnostics? {
        if (!nativeLoaded) return null
        val raw = runCatching { nativeGetDiagnosticsJson() }.getOrNull() ?: return null
        val obj = runCatching { diagJson.parseToJsonElement(raw).jsonObject }.getOrNull() ?: return null
        val model = obj["client_model"]?.jsonPrimitive?.contentOrNull.orEmpty()
        return AirPlayClientDiagnostics(
            clientName = obj["client_name"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            clientIp = obj["client_ip"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            clientModel = model,
            platformLabel = inferApplePlatformLabel(model),
            rxVideoBytes = obj["rx_video_bytes"]?.jsonPrimitive?.longOrNull ?: 0L,
            rxVideoFrames = obj["rx_video_frames"]?.jsonPrimitive?.longOrNull ?: 0L,
            rxAudioBytes = obj["rx_audio_bytes"]?.jsonPrimitive?.longOrNull ?: 0L,
        )
    }

    init {
        nativeLoaded = runCatching {
            System.loadLibrary("quickscreen_jni")
            true
        }.getOrElse {
            Log.w(TAG, "libquickscreen_jni unavailable: ${it.message}")
            false
        }
        updateAvailability { it.copy(nativeLoaded = nativeLoaded) }
    }

    fun start(
        broadcastName: String,
        deviceId: String,
        airplayPort: Int = 7000,
        raopPort: Int = 5000,
    ): Boolean {
        if (!nativeLoaded) {
            updateAvailability { AirPlayAvailability(nativeLoaded = false) }
            return false
        }
        val boundPort = nativeStart(broadcastName, deviceId, airplayPort, raopPort)
        val ok = boundPort > 0
        lastAdvertisedBroadcastName = if (ok) broadcastName else null
        updateAvailability {
            it.copy(
                nativeLoaded = true,
                listening = ok,
                listeningPort = if (ok) boundPort else 0,
            )
        }
        Log.i(TAG, "UxPlayBridge.start('$broadcastName') -> boundPort=$boundPort")
        return ok
    }

    fun updateBroadcastName(newName: String) {
        if (newName == lastAdvertisedBroadcastName) return
        val testHook = updateBroadcastNameHookForTest
        if (testHook != null) {
            if (testHook(newName)) {
                lastAdvertisedBroadcastName = newName
            }
            return
        }
        if (!nativeLoaded || !_availability.value.listening) return
        if (nativeUpdateBroadcastName(newName)) {
            lastAdvertisedBroadcastName = newName
        }
    }

    internal fun configureMirror(width: Int, height: Int, fps: Int) {
        if (nativeLoaded) nativeConfigureMirror(width, height, fps)
    }

    fun updatePin(pinOrNull: String?): Boolean {
        if (!nativeLoaded) return false
        return nativeSetPin(pinOrNull?.takeIf { it.isNotBlank() })
    }

    fun selfTestCallbacks(): Boolean {
        if (!nativeLoaded) return false
        return nativeSelfTestCallbacks()
    }

    fun disconnectCurrent(reason: String) {
        val hadOwnedSession = synchronized(sessionLock) {
            val prev = ownedSessionId
            if (prev != null) {
                retiredAudioStreamId = latestAudioStreamId
                retiredMediaId = maxOf(retiredMediaId, ownedMediaId)
                ownedMediaId = 0
            }
            ownedSessionId = null
            ownedSessionMode = null
            pendingHlsTransport = null
            prev != null
        }
        if (nativeLoaded) {
            nativeDisconnectCurrent(reason)
        }
        raopAudioDecoder.release()
        // Only tear down shared video/audio if AirPlay actually owned the active session (E2),
        // and preserve the mounted SurfaceView Surface across rapid handoffs!
        if (hadOwnedSession) {
            videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
            audioSink.stop()
        }
    }

    fun consumePendingHlsTransportState(sessionId: String): PendingHlsTransportState? {
        if (sessionId.isBlank()) return null
        return synchronized(sessionLock) {
            val current = pendingHlsTransport
            if (
                current == null ||
                current.sessionId != sessionId ||
                (current.desiredRate == null && current.scrubPositionMs == null)
            ) {
                null
            } else {
                pendingHlsTransport = PendingHlsTransportState(sessionId = sessionId)
                current
            }
        }
    }

    fun reportHlsPlayback(
        playWhenReady: Boolean,
        isPlaying: Boolean,
        isReady: Boolean,
        isBuffering: Boolean,
        speed: Float,
        positionMs: Long,
        durationMs: Long,
    ) {
        if (!nativeLoaded) return
        nativeReportHlsPlayback(
            playWhenReady = playWhenReady,
            isPlaying = isPlaying,
            isReady = isReady,
            isBuffering = isBuffering,
            speed = speed,
            positionSec = (positionMs.coerceAtLeast(0L)) / 1_000.0,
            durationSec = (durationMs.coerceAtLeast(0L)) / 1_000.0,
        )
    }

    fun stop() {
        synchronized(sessionLock) {
            ownedSessionId = null
            ownedSessionMode = null
            pendingHlsTransport = null
        }
        lastAdvertisedBroadcastName = null
        if (nativeLoaded) {
            nativeStop()
        }
        unregisterAllMdns()
        raopAudioDecoder.release()
        updateAvailability {
            AirPlayAvailability(nativeLoaded = nativeLoaded)
        }
    }

    private fun isOwningActiveSession(): Boolean {
        val owned = ownedSessionId ?: return false
        val active = coordinator.state.value
        return active.sessionId == owned && (
            active.state == CastState.CASTING_AP_MIRROR ||
                active.state == CastState.CASTING_AP_VIDEO ||
                active.state == CastState.CASTING_AP_AUDIO
            )
    }

    private fun isOwningMirrorSession(): Boolean {
        val owned = ownedSessionId ?: return false
        val active = coordinator.state.value
        return ownedSessionMode == CastState.CASTING_AP_MIRROR &&
            active.sessionId == owned &&
            active.state == CastState.CASTING_AP_MIRROR
    }

    private fun updateAvailability(transform: (AirPlayAvailability) -> AirPlayAvailability) {
        val next = transform(_availability.value)
        _availability.value = next
        onAvailabilityChanged(next)
    }

    // --- DNS-SD callbacks invoked from android_dnssd_shim.c via uxplay_jni.cpp ---

    @Suppress("unused")
    fun onNativeRegisterMdns(
        serviceType: String,
        instanceName: String,
        port: Int,
        txtWire: ByteArray?,
    ): Boolean {
        return synchronized(mdnsLock) {
            val ad = Advertisement(instanceName, port, txtWire?.copyOf())
            advertisements[serviceType] = ad
            publishMdns(serviceType, ad.name, ad.port, ad.txt, 0)
        }
    }

    internal fun publishedEndpoint(type: String): DiscoveryEndpoint? = synchronized(mdnsLock) {
        val name = publishedNames[type] ?: return@synchronized null
        advertisements[type]?.let { DiscoveryEndpoint(name, it.port) }
    }

    // Replay the exact native TXT, including the receiver identity, without touching RTSP.
    internal fun refreshAdvertisement(type: String) {
        synchronized(mdnsLock) {
            val ad = advertisements[type] ?: return
            publishMdns(type, ad.name, ad.port, ad.txt, 0)
        }
    }

    private fun publishMdns(
        serviceType: String, instanceName: String, port: Int, txtWire: ByteArray?, attempt: Int,
    ): Boolean {
        val mgr = nsdManager ?: run {
            Log.w(TAG, "NsdManager unavailable; cannot advertise $serviceType")
            return false
        }
        if (port <= 0) return false

        unregisterMdnsType(serviceType)

        val info = NsdServiceInfo().apply {
            this.serviceName = instanceName
            this.serviceType = serviceType
            this.port = port
            if (txtWire != null && txtWire.isNotEmpty()) {
                for ((k, v) in parseDnsSdTxtWire(txtWire)) {
                    setAttribute(k, v)
                }
            }
        }

        val listener = object : NsdManager.RegistrationListener {
            private fun current() = synchronized(mdnsLock) { registeredListeners[serviceType] === this }

            fun retry() {
                if (attempt >= 5) return
                synchronized(mdnsLock) {
                    if (!current() || serviceType in mdnsRetries) return
                    val retry = Runnable {
                        synchronized(mdnsLock) {
                            if (current()) publishMdns(serviceType, instanceName, port, txtWire, attempt + 1)
                        }
                    }
                    mdnsRetries[serviceType] = retry
                    mdnsHandler.postDelayed(retry, 1000L shl attempt)
                }
            }

            private fun published(name: String?) {
                synchronized(mdnsLock) {
                    if (!current()) return
                    if (name == null) publishedNames.remove(serviceType) else publishedNames[serviceType] = name
                    updateAvailability { cur ->
                        when {
                            serviceType.contains("_airplay") -> cur.copy(airplayMdnsPublished = name != null)
                            serviceType.contains("_raop") -> cur.copy(raopMdnsPublished = name != null)
                            else -> cur
                        }
                    }
                }
            }

            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                published(serviceInfo.serviceName)
                Log.i(TAG, "AirPlay mDNS published: $serviceType")
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                published(null)
                retry()
                Log.w(TAG, "AirPlay mDNS registration failed for $serviceType: err=$errorCode")
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = published(null)

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }

        synchronized(mdnsLock) {
            registeredListeners[serviceType] = listener
        }
        return runCatching {
            mgr.registerService(info, listener)
            true
        }.getOrElse { e ->
            Log.w(TAG, "NsdManager.registerService($serviceType) threw: ${e.message}")
            listener.retry()
            false
        }
    }

    @Suppress("unused")
    fun onNativeUnregisterMdns(serviceType: String) {
        synchronized(mdnsLock) {
            advertisements.remove(serviceType)
            unregisterMdnsType(serviceType)
        }
    }

    private fun unregisterMdnsType(serviceType: String) {
        val listener = synchronized(mdnsLock) {
            publishedNames.remove(serviceType)
            mdnsRetries.remove(serviceType)?.let { mdnsHandler.removeCallbacks(it) }
            registeredListeners.remove(serviceType)
        } ?: return
        runCatching { nsdManager?.unregisterService(listener) }
        updateAvailability { cur ->
            when {
                serviceType.contains("_airplay") -> cur.copy(airplayMdnsPublished = false)
                serviceType.contains("_raop") -> cur.copy(raopMdnsPublished = false)
                else -> cur
            }
        }
    }

    private fun unregisterAllMdns() {
        val listeners = synchronized(mdnsLock) {
            val copy = registeredListeners.values.toList()
            advertisements.clear()
            publishedNames.clear()
            registeredListeners.clear()
            mdnsRetries.values.forEach { mdnsHandler.removeCallbacks(it) }
            mdnsRetries.clear()
            copy
        }
        listeners.forEach { listener ->
            runCatching { nsdManager?.unregisterService(listener) }
        }
    }

    // --- Media & Session callbacks invoked from uxplay_jni.cpp ---

    @Suppress("unused")
    fun onNativeMirrorStartWithFormat(
        deviceName: String,
        isHevc: Boolean,
        width: Int,
        height: Int,
        mediaId: Long = 0,
    ): Boolean = synchronized(sessionLock) {
        if (mediaId != 0L && mediaId <= retiredMediaId) return false
        val mime = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val codecStr = if (isHevc) "h265" else "h264"
        val upgrade = ownedSessionId?.takeIf {
            ownedSessionMode == CastState.CASTING_AP_AUDIO && mediaId == ownedMediaId
        }
        val admission = coordinator.requestAirPlayMirror(deviceName, codecStr, width, height, upgrade)
        if (admission is SessionAdmission.Admitted) {
            synchronized(sessionLock) {
                ownedSessionId = admission.sessionId
                currentVideoMime = mime
                ownedMediaId = mediaId
                ownedSessionMode = CastState.CASTING_AP_MIRROR
                pendingHlsTransport = null
            }
            videoDecoder.clearCachedCsd()
            if (width > 0 && height > 0) {
                videoDecoder.notifyStreamGeometryHint(mime, width, height)
            }
            return true
        }
        return false
    }

    @Suppress("unused")
    fun onNativeMirrorStart(deviceName: String): Boolean =
        onNativeMirrorStartWithFormat(deviceName, isHevc = false, width = 0, height = 0)

    @Suppress("unused")
    fun onNativeVideoFormat(isHevc: Boolean, width: Int, height: Int) {
        val mime = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        currentVideoMime = mime
        if (!isOwningMirrorSession()) return
        val codecStr = if (isHevc) "h265" else "h264"
        ownedSessionId?.let { coordinator.updateAirPlayMirrorFormat(it, codecStr, width, height) }
        if (width > 0 && height > 0) {
            videoDecoder.updateStreamFormat(mime, width, height)
        }
    }

    @Suppress("unused")
    fun onNativeVideoNal(
        nalBytes: ByteArray,
        ptsUs: Long,
        isCodecConfig: Boolean,
        isKeyFrame: Boolean,
        isHevc: Boolean,
    ) {
        if (!isOwningMirrorSession()) return
        val mime = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        currentVideoMime = mime
        val codecStr = if (isHevc) "h265" else "h264"
        if (coordinator.state.value.videoCodec != codecStr) {
            ownedSessionId?.let { coordinator.updateAirPlayMirrorFormat(it, codecStr, 0, 0) }
        }
        videoDecoder.submitAnnexBFrame(
            nalBytes = nalBytes,
            ptsUs = ptsUs,
            isCodecConfig = isCodecConfig,
            isKeyFrame = isKeyFrame,
            mimeHint = mime,
        )
    }

    @Suppress("unused")
    fun onNativeHlsUrl(deviceName: String, mediaUrl: String, startPositionSec: Double): Boolean {
        val admission = coordinator.requestAirPlayVideo(deviceName, mediaUrl, startPositionSec)
        if (admission is SessionAdmission.Admitted) {
            synchronized(sessionLock) {
                ownedSessionId = admission.sessionId
                ownedSessionMode = CastState.CASTING_AP_VIDEO
                pendingHlsTransport = PendingHlsTransportState(sessionId = admission.sessionId)
            }
            raopAudioDecoder.release()
            videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
            audioSink.stop()
            onHlsUrlRequested(mediaUrl, startPositionSec)
            return true
        }
        return false
    }

    private fun activeAirPlayVideoSessionId(): String? {
        val owned = ownedSessionId ?: return null
        val active = coordinator.state.value
        return if (
            active.sessionId == owned &&
            active.state == CastState.CASTING_AP_VIDEO &&
            active.activeMode == "airplay_video"
        ) {
            owned
        } else {
            null
        }
    }

    @Suppress("unused")
    fun onNativeHlsScrub(positionSec: Double) {
        val sid = activeAirPlayVideoSessionId() ?: return
        val posMs = (positionSec * 1_000.0).toLong().coerceAtLeast(0L)
        synchronized(sessionLock) {
            val current = pendingHlsTransport
            if (current != null && current.sessionId == sid) {
                pendingHlsTransport = current.copy(scrubPositionMs = posMs)
            }
        }
        Log.i(TAG, "onNativeHlsScrub: posMs=$posMs sid=$sid")
        _hlsCommands.tryEmit(
            HlsRemoteCommand.Scrub(
                positionMs = posMs,
                sessionId = sid,
                sourceMode = "airplay_video",
            ),
        )
    }

    @Suppress("unused")
    fun onNativeHlsRate(rate: Float) {
        val sid = activeAirPlayVideoSessionId() ?: return
        synchronized(sessionLock) {
            val current = pendingHlsTransport
            if (current != null && current.sessionId == sid) {
                pendingHlsTransport = current.copy(desiredRate = rate)
            }
        }
        Log.i(TAG, "onNativeHlsRate: rate=$rate sid=$sid")
        _hlsCommands.tryEmit(
            HlsRemoteCommand.SetRate(
                rate = rate,
                sessionId = sid,
                sourceMode = "airplay_video",
            ),
        )
    }

    @Suppress("unused")
    fun onNativeHlsStop() {
        synchronized(sessionLock) {
            pendingHlsTransport = null
        }
        val sid = activeAirPlayVideoSessionId() ?: return
        _hlsCommands.tryEmit(
            HlsRemoteCommand.Stop(
                sessionId = sid,
                sourceMode = "airplay_video",
            ),
        )
        onNativeSessionEnded("airplay_hls_stop")
    }

    @Suppress("unused")
    fun onNativeRaopAudio(
        ct: Int, audioBytes: ByteArray, ptsMs: Long, streamId: Long,
        mediaId: Long = 0, usingScreen: Boolean = false,
    ) {
        if (audioBytes.isEmpty()) return
        synchronized(sessionLock) {
            if (streamId < latestAudioStreamId || streamId <= retiredAudioStreamId) return
            if (mediaId != 0L && mediaId <= retiredMediaId) return
            val ownsSession = isOwningActiveSession()
            if (usingScreen && (!ownsSession || ownedSessionMode != CastState.CASTING_AP_MIRROR)) return
            if (ownsSession && ownedSessionMode == CastState.CASTING_AP_MIRROR && mediaId != ownedMediaId) return
            if (!ownsSession || (ownedSessionMode == CastState.CASTING_AP_AUDIO && mediaId != ownedMediaId)) {
                val admission = coordinator.requestAirPlayAudio("AirPlay 音频")
                if (admission !is SessionAdmission.Admitted) return
                ownedSessionId = admission.sessionId
                ownedMediaId = mediaId
                ownedSessionMode = CastState.CASTING_AP_AUDIO
            }
            if (ownedSessionMode == CastState.CASTING_AP_VIDEO) return
            latestAudioStreamId = streamId
            lastAudioPacketNanos = System.nanoTime()
        }
        try {
            raopAudioDecoder.decodeAndPlay(ct, audioBytes, ptsMs)
        } catch (e: RuntimeException) {
            // Local audio device failures must not abort the RTP worker or mirroring.
            Log.w(TAG, "Audio output unavailable: " + e.javaClass.simpleName)
            raopAudioDecoder.release()
        }
    }

    @Suppress("unused")
    fun onNativeAudioFlush() {
        if (!isOwningActiveSession()) return
        raopAudioDecoder.flush()
    }

    @Suppress("unused")
    fun onNativeRaopAudioEnded(streamId: Long) = synchronized(sessionLock) {
        if (streamId == latestAudioStreamId) {
            retiredAudioStreamId = streamId
            endAudioOnlySession("airplay_audio_stopped")
        }
    }

    internal fun expireIdleAudio(nowNanos: Long) = synchronized(sessionLock) {
        if (nowNanos - lastAudioPacketNanos >= AUDIO_IDLE_TIMEOUT_NS) {
            endAudioOnlySession("airplay_audio_timeout")
        }
    }

    // The audio worker also feeds mirroring. Only a standalone audio session can end here.
    private fun endAudioOnlySession(reason: String) {
        val id = ownedSessionId ?: return
        val active = coordinator.state.value
        if (ownedSessionMode != CastState.CASTING_AP_AUDIO ||
            active.state != CastState.CASTING_AP_AUDIO || active.sessionId != id
        ) return
        ownedSessionId = null
        ownedSessionMode = null
        if (coordinator.endSession(id, reason)) {
            raopAudioDecoder.release()
            audioSink.stop()
        }
    }

    @Suppress("unused")
    fun onNativeMirrorEnded(reason: String, mediaId: Long = 0) {
        val mirrorSessionToEnd = synchronized(sessionLock) {
            if (mediaId != ownedMediaId) return
            val id = ownedSessionId
            val active = coordinator.state.value
            if (
                id != null &&
                ownedSessionMode == CastState.CASTING_AP_MIRROR &&
                active.sessionId == id &&
                active.state == CastState.CASTING_AP_MIRROR
            ) {
                ownedSessionId = null
                ownedSessionMode = null
                id
            } else {
                null
            }
        }
        if (mirrorSessionToEnd != null && coordinator.endSession(mirrorSessionToEnd, reason)) {
            videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
            raopAudioDecoder.release()
            audioSink.stop()
        }
    }

    @Suppress("unused")
    fun onNativeSessionEnded(reason: String) {
        val sessionToEnd = synchronized(sessionLock) {
            val id = ownedSessionId
            pendingHlsTransport = null
            // Only tear down if this bridge actually still owns the currently active session!
            if (id != null && coordinator.state.value.sessionId == id) {
                ownedSessionId = null
                ownedSessionMode = null
                id
            } else {
                ownedSessionId = null
                ownedSessionMode = null
                null
            }
        }
        if (sessionToEnd != null && coordinator.endSession(sessionToEnd, reason)) {
            raopAudioDecoder.release()
            videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
            audioSink.stop()
        }
    }

    private external fun nativeStart(
        broadcastName: String,
        deviceId: String,
        airplayPort: Int,
        raopPort: Int,
    ): Int

    private external fun nativeUpdateBroadcastName(newBroadcastName: String): Boolean
    private external fun nativeConfigureMirror(width: Int, height: Int, fps: Int)
    private external fun nativeSetPin(pinOrNull: String?): Boolean
    private external fun nativeSelfTestCallbacks(): Boolean
    private external fun nativeDisconnectCurrent(reason: String)
    private external fun nativeReportHlsPlayback(
        playWhenReady: Boolean,
        isPlaying: Boolean,
        isReady: Boolean,
        isBuffering: Boolean,
        speed: Float,
        positionSec: Double,
        durationSec: Double,
    )
    private external fun nativeGetDiagnosticsJson(): String?
    private external fun nativeStop()

    companion object {
        private const val TAG = "UxPlayBridge"
        private const val AUDIO_IDLE_TIMEOUT_NS = 30_000_000_000L

        internal fun parseDnsSdTxtWire(wire: ByteArray): Map<String, String> {
            val out = LinkedHashMap<String, String>()
            var idx = 0
            while (idx < wire.size) {
                val len = wire[idx].toInt() and 0xFF
                idx += 1
                if (len == 0 || idx + len > wire.size) break
                val entry = String(wire, idx, len, StandardCharsets.UTF_8)
                idx += len
                val eq = entry.indexOf('=')
                if (eq > 0) {
                    out[entry.substring(0, eq)] = entry.substring(eq + 1)
                }
            }
            return out
        }
    }
}
