package com.quickscreen.tv.airplay

import android.media.MediaFormat
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log
import com.quickscreen.tv.coordinator.AudioTrackMetadata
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
import java.nio.charset.StandardCharsets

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
    private val nsdManager: NsdManager?,
    private val onHlsUrlRequested: (url: String, startPositionSec: Double) -> Unit,
    private val onAvailabilityChanged: (AirPlayAvailability) -> Unit = {},
) {
    private val sessionLock = Any()
    private val mdnsLock = Any()
    private val raopAudioDecoder = RaopAudioDecoder(audioSink)
    private val registeredListeners = mutableMapOf<String, NsdManager.RegistrationListener>()

    @Volatile
    private var ownedSessionId: String? = null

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
            ownedSessionId = null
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

    fun reportHlsPlayback(isPlaying: Boolean, positionMs: Long, durationMs: Long) {
        if (!nativeLoaded) return
        nativeReportHlsPlayback(
            isPlaying = isPlaying,
            positionSec = (positionMs.coerceAtLeast(0L)) / 1_000.0,
            durationSec = (durationMs.coerceAtLeast(0L)) / 1_000.0,
        )
    }

    fun stop() {
        synchronized(sessionLock) {
            ownedSessionId = null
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
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                Log.i(TAG, "AirPlay mDNS published: ${serviceInfo.serviceType} -> '${serviceInfo.serviceName}':$port")
                updateAvailability { cur ->
                    when {
                        serviceType.contains("_airplay") -> cur.copy(airplayMdnsPublished = true)
                        serviceType.contains("_raop") -> cur.copy(raopMdnsPublished = true)
                        else -> cur
                    }
                }
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "AirPlay mDNS registration failed for $serviceType: err=$errorCode")
                updateAvailability { cur ->
                    when {
                        serviceType.contains("_airplay") -> cur.copy(airplayMdnsPublished = false)
                        serviceType.contains("_raop") -> cur.copy(raopMdnsPublished = false)
                        else -> cur
                    }
                }
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                updateAvailability { cur ->
                    when {
                        serviceType.contains("_airplay") -> cur.copy(airplayMdnsPublished = false)
                        serviceType.contains("_raop") -> cur.copy(raopMdnsPublished = false)
                        else -> cur
                    }
                }
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }

        synchronized(mdnsLock) {
            registeredListeners[serviceType] = listener
        }
        return runCatching {
            mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
            true
        }.getOrElse { e ->
            Log.w(TAG, "NsdManager.registerService($serviceType) threw: ${e.message}")
            synchronized(mdnsLock) { registeredListeners.remove(serviceType) }
            false
        }
    }

    @Suppress("unused")
    fun onNativeUnregisterMdns(serviceType: String) {
        unregisterMdnsType(serviceType)
    }

    private fun unregisterMdnsType(serviceType: String) {
        val listener = synchronized(mdnsLock) { registeredListeners.remove(serviceType) } ?: return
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
            registeredListeners.clear()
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
    ): Boolean {
        val mime = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        currentVideoMime = mime
        val codecStr = if (isHevc) "h265" else "h264"
        val admission = coordinator.requestAirPlayMirror(deviceName, codecStr, width, height)
        if (admission is SessionAdmission.Admitted) {
            synchronized(sessionLock) {
                ownedSessionId = admission.sessionId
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
        if (!isOwningActiveSession()) return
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
        if (!isOwningActiveSession()) return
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
            }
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
        _hlsCommands.tryEmit(
            HlsRemoteCommand.Scrub(
                positionMs = (positionSec * 1_000.0).toLong().coerceAtLeast(0L),
                sessionId = sid,
                sourceMode = "airplay_video",
            ),
        )
    }

    @Suppress("unused")
    fun onNativeHlsRate(rate: Float) {
        val sid = activeAirPlayVideoSessionId() ?: return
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
    fun onNativeRaopAudio(ct: Int, audioBytes: ByteArray, ptsMs: Long) {
        // Verify active session ownership before touching the shared audio sink!
        if (!isOwningActiveSession()) {
            // If TV is idle, pure RAOP audio (without metadata yet) can request an audio session.
            if (coordinator.state.value.state == CastState.IDLE) {
                val admission = coordinator.requestAirPlayAudio(
                    deviceName = "Apple 音频设备",
                    metadata = AudioTrackMetadata(title = "AirPlay 音频"),
                )
                if (admission is SessionAdmission.Admitted) {
                    synchronized(sessionLock) { ownedSessionId = admission.sessionId }
                } else {
                    return
                }
            } else {
                return
            }
        }
        raopAudioDecoder.decodeAndPlay(ct, audioBytes, ptsMs)
    }

    @Suppress("unused")
    fun onNativeAudioFlush() {
        if (!isOwningActiveSession()) return
        raopAudioDecoder.flush()
    }

    @Suppress("unused")
    fun onNativeAudioMetadata(deviceName: String, title: String, artist: String, album: String) {
        val admission = coordinator.requestAirPlayAudio(
            deviceName = deviceName,
            metadata = AudioTrackMetadata(title = title, artist = artist, album = album),
        )
        if (admission is SessionAdmission.Admitted) {
            synchronized(sessionLock) {
                ownedSessionId = admission.sessionId
            }
        }
    }

    @Suppress("unused")
    fun onNativeSessionEnded(reason: String) {
        val sessionToEnd = synchronized(sessionLock) {
            val id = ownedSessionId
            // Only tear down if this bridge actually still owns the currently active session!
            if (id != null && coordinator.state.value.sessionId == id) {
                ownedSessionId = null
                id
            } else {
                ownedSessionId = null
                null
            }
        }
        if (sessionToEnd != null) {
            coordinator.endSession(sessionToEnd, reason)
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
    private external fun nativeSetPin(pinOrNull: String?): Boolean
    private external fun nativeSelfTestCallbacks(): Boolean
    private external fun nativeDisconnectCurrent(reason: String)
    private external fun nativeReportHlsPlayback(isPlaying: Boolean, positionSec: Double, durationSec: Double)
    private external fun nativeStop()

    companion object {
        private const val TAG = "UxPlayBridge"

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
