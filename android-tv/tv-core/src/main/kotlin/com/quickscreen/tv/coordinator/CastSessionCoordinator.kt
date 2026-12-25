package com.quickscreen.tv.coordinator

import com.quickscreen.tv.config.DEFAULT_MEDIA_PORT
import com.quickscreen.tv.config.QuickScreenConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList

enum class CastState {
    IDLE,
    PIN_CHALLENGE,
    CASTING_QSD,
    CASTING_AP_MIRROR,
    CASTING_AP_VIDEO,
    CASTING_AP_AUDIO,
    RECONNECT_GRACE,
}

data class IncomingQsdSession(
    val clientId: String,
    val clientName: String,
    val supportedCodecs: List<String> = listOf("h265", "h264"),
    val desiredMode: String = "mirror",
    val width: Int = 1920,
    val height: Int = 1080,
    val fps: Int = 60,
    val audioEnabled: Boolean = true,
)

sealed interface SessionAdmission {
    data class Admitted(
        val sessionId: String,
        val sessionToken: String,
        val selectedCodec: String,
        val udpMediaPort: Int,
        val gracePeriodSec: Int,
        val mediaGeneration: Long = 0L,
    ) : SessionAdmission

    data class PinChallenge(
        val challengeId: String,
        val nonce: String,
        val displayedPin: String,
    ) : SessionAdmission

    data class Rejected(
        val code: String,
        val currentCaster: String? = null,
    ) : SessionAdmission
}

enum class ResumeResult {
    Resumed,
    Rejected,
}

data class EngineHealth(
    val qsdLoaded: Boolean = false,
    val qsdListening: Boolean = false,
    val qsdPort: Int = 0,
    val airplayLoaded: Boolean = false,
    val airplayListening: Boolean = false,
    val airplayMdnsPublished: Boolean = false,
)

data class CastSessionSnapshot(
    val state: CastState = CastState.IDLE,
    val sessionId: String? = null,
    val activeCaster: String? = null,
    val activeMode: String? = null,
    val width: Int = 0,
    val height: Int = 0,
    val fps: Int = 0,
    val audioEnabled: Boolean = true,
    val activeMediaUrl: String? = null,
    val graceRemainingSec: Int = 0,
    val activePin: String? = null,
    val videoCodec: String? = null,
    val videoWidth: Int = width,
    val videoHeight: Int = height,
    val activeMediaStartPositionSec: Double = 0.0,
    val engineHealth: EngineHealth = EngineHealth(),
    val hasFirstFrame: Boolean = false,
    val appInForeground: Boolean = true,
    val mediaGeneration: Long = 0L,
) {
    val isBusy: Boolean
        get() = state != CastState.IDLE && state != CastState.PIN_CHALLENGE
}

interface EngineEventSink {
    fun onPreemptQsd(sessionId: String, byClientName: String) {}
    fun onStopAirPlayMirror(reason: String) {}
    fun onStopAirPlayVideo(reason: String) {}
    fun onStopDlnaVideo(reason: String) {}
    fun onStopAirPlayAudio(reason: String) {}
    fun onSessionEnded(sessionId: String, reason: String) {}
    fun onPolicyChanged(requiredPin: String?, preemptionPolicy: String) {}
    fun onExternalBusyChanged(activeAirPlayCaster: String?) {}

    companion object {
        val NoOp: EngineEventSink = object : EngineEventSink {}
    }
}

interface MdnsAdvertiser {
    fun publish(broadcastName: String, txtRecords: Map<String, String>)

    companion object {
        val NoOp: MdnsAdvertiser = object : MdnsAdvertiser {
            override fun publish(broadcastName: String, txtRecords: Map<String, String>) = Unit
        }
    }
}

class CastSessionCoordinator(
    initialConfig: QuickScreenConfig,
    private val scope: CoroutineScope,
    private val engineSink: EngineEventSink = EngineEventSink.NoOp,
    private val mdnsAdvertiser: MdnsAdvertiser = MdnsAdvertiser.NoOp,
    private val appVersion: String = "1.0.0",
    supportedCodecs: List<String> = listOf("h265", "h264"),
    maxResolution: String = "3840x2160@60",
    codecCapabilities: String = "",
    private val gracePeriodSec: Int = 15,
    private val udpMediaPort: Int = DEFAULT_MEDIA_PORT,
    private val nonceGenerator: () -> String = PinAuth::generateNonce,
    private val dynamicPinGenerator: () -> String = PinAuth::generateDynamicPin,
) {
    private data class PendingPinChallenge(
        val challengeId: String,
        val nonce: String,
        val expectedPin: String,
        val request: IncomingQsdSession,
    )

    private data class PendingSideEffects(
        val actions: List<() -> Unit> = emptyList(),
        val policyNotification: Pair<String?, String>? = null,
    )

    private val lock = Any()
    private val policyListeners = CopyOnWriteArrayList<(String?, String) -> Unit>()
    private val rotatedSessionIds = ArrayDeque<String>()
    private var config: QuickScreenConfig = initialConfig.clamped()
    private var currentSupportedCodecs: List<String> = normalizeSupportedCodecs(supportedCodecs)
        .ifEmpty { DEFAULT_SUPPORTED_CODECS }
    private var outputPixels: String? = null
    fun displayPixels(): String? = synchronized(lock) { outputPixels }

    fun updateDisplayPixels(width: Int, height: Int, hz: Int) {
        if (width !in 1..32768 || height !in 1..32768 || hz !in 1..1000) return
        synchronized(lock) {
            val pixels = "${width}x${height}@$hz"
            if (outputPixels != pixels) {
                outputPixels = pixels
                publishMdnsIfNeeded()
            }
        }
    }

    private var currentMaxResolution: String = maxResolution
    private var currentCodecCapabilities: String = codecCapabilities.trim()
    private var nextMediaGeneration: Long = 0L
    private var activeSessionToken: String? = null
    private var pendingChallenge: PendingPinChallenge? = null
    private var graceJob: Job? = null
    private var lastBroadcastName: String = ""
    private var lastPublishedTxt: Map<String, String> = emptyMap()
    private var dynamicPin: String? = null
    private var lastNotifiedPin: String? = null
    private var lastNotifiedPreemptionPolicy: String = config.security.preemptionPolicy
    private var appInForeground: Boolean = true

    private val _engineHealth = MutableStateFlow(EngineHealth())
    val engineHealth: StateFlow<EngineHealth> = _engineHealth.asStateFlow()

    private val _diagnosticsEnabled = MutableStateFlow(config.security.diagnosticsEnabled)
    val diagnosticsEnabled: StateFlow<Boolean> = _diagnosticsEnabled.asStateFlow()

    private val _activePinFlow = MutableStateFlow<String?>(null)
    val activePinFlow: StateFlow<String?> = _activePinFlow.asStateFlow()

    private val _state = MutableStateFlow(CastSessionSnapshot())
    val state: StateFlow<CastSessionSnapshot> = _state.asStateFlow()

    init {
        if (config.security.castPinEnabled && config.security.castPinMode == "dynamic") {
            dynamicPin = dynamicPinGenerator()
        }
        val initialPin = currentRequiredPinLocked()
        lastNotifiedPin = initialPin
        _activePinFlow.value = initialPin
        _state.value = idleSnapshotLocked()
        publishMdnsIfNeeded(force = true)
    }

    fun currentRequiredPin(): String? = synchronized(lock) {
        currentRequiredPinLocked()
    }

    fun maxResolution(): String = synchronized(lock) {
        currentMaxResolution
    }

    fun updateMaxResolution(maxRes: String) {
        val normalized = maxRes.trim()
        if (normalized.isBlank()) return
        synchronized(lock) {
            if (normalized != currentMaxResolution) {
                currentMaxResolution = normalized
                publishMdnsIfNeeded()
            }
        }
    }

    fun updateMaxResolution(width: Int, height: Int, fps: Int = 60) {
        if (width <= 0 || height <= 0) return
        val formatted = "${maxOf(width, height)}x${minOf(width, height)}@${fps.coerceIn(24, 120)}"
        updateMaxResolution(formatted)
    }

    fun supportedCodecsList(): List<String> = synchronized(lock) {
        currentSupportedCodecs
    }

    fun updateSupportedCodecs(codecs: List<String>) {
        val normalized = normalizeSupportedCodecs(codecs)
        if (normalized.isEmpty()) return
        synchronized(lock) {
            if (normalized != currentSupportedCodecs) {
                currentSupportedCodecs = normalized
                publishMdnsIfNeeded()
            }
        }
    }

    fun codecCapabilities(): String = synchronized(lock) {
        currentCodecCapabilities
    }

    fun updateCodecCapabilities(codecCaps: String) {
        val normalized = codecCaps.trim()
        synchronized(lock) {
            if (normalized != currentCodecCapabilities) {
                currentCodecCapabilities = normalized
                publishMdnsIfNeeded()
            }
        }
    }

    fun markFirstFrameRendered(rendered: Boolean = true, expectedMediaGeneration: Long? = null) = synchronized(lock) {
        val current = _state.value
        // Live surfaces and URL players can notify us after a replacement or a stop.
        if (expectedMediaGeneration != null) {
            if (current.state != CastState.CASTING_AP_VIDEO || current.mediaGeneration != expectedMediaGeneration) return@synchronized
        } else if (current.state != CastState.CASTING_QSD && current.state != CastState.CASTING_AP_MIRROR) {
            return@synchronized
        }
        val effective = rendered && current.isBusy
        if (current.hasFirstFrame != effective) {
            _state.value = current.copy(hasFirstFrame = effective)
        }
    }

    // Only a visible receiver leaving the screen ends a session. An incoming
    // cast while already in the background must survive until the activity starts.
    fun updateAppForeground(inForeground: Boolean) {
        val effects = synchronized(lock) {
            if (appInForeground == inForeground) return
            appInForeground = inForeground
            val current = _state.value
            if (!inForeground && current.state != CastState.IDLE) {
                disconnectLocked(current)
            } else {
                _state.value = current.copy(appInForeground = inForeground)
                null
            }
        }
        effects?.let(::runSideEffects)
    }

    // Activity.startActivity may succeed even when Android blocks background
    // launches. Only a visible activity acknowledges a new cast.
    suspend fun observeCastActivation(requestLaunch: () -> Unit, showHint: (Boolean) -> Unit) {
        state.map { snapshot ->
            snapshot.sessionId?.takeIf {
                !snapshot.appInForeground && snapshot.state in setOf(
                    CastState.CASTING_QSD, CastState.CASTING_AP_MIRROR,
                    CastState.CASTING_AP_VIDEO, CastState.CASTING_AP_AUDIO,
                )
            }
        }.distinctUntilChanged().collectLatest { id ->
            if (id == null || state.value.appInForeground || state.value.sessionId != id) return@collectLatest
            requestLaunch()
            delay(1_500)
            if (state.value.appInForeground || state.value.sessionId != id) return@collectLatest
            showHint(true)
            try {
                delay(10_500)
                val effects = synchronized(lock) {
                    val current = _state.value
                    if (current.appInForeground || current.sessionId != id) null else disconnectLocked(current)
                }
                effects?.let(::runSideEffects)
            } finally {
                showHint(false)
            }
        }
    }

    fun rotateDynamicPin(): String? {
        val notification: Pair<String?, String>? = synchronized(lock) {
            if (!config.security.castPinEnabled || config.security.castPinMode != "dynamic") {
                return@synchronized null
            }
            val nextPin = dynamicPinGenerator()
            dynamicPin = nextPin
            _activePinFlow.value = nextPin
            val current = _state.value
            if (current.state != CastState.PIN_CHALLENGE) {
                _state.value = current.copy(activePin = nextPin)
            }
            lastNotifiedPin = nextPin
            lastNotifiedPreemptionPolicy = config.security.preemptionPolicy
            nextPin to config.security.preemptionPolicy
        }
        if (notification != null) {
            notifyPolicyListeners(notification.first, notification.second)
            return notification.first
        }
        return null
    }

    fun addPolicyListener(listener: (requiredPin: String?, preemptionPolicy: String) -> Unit) {
        policyListeners += listener
    }

    fun removePolicyListener(listener: (requiredPin: String?, preemptionPolicy: String) -> Unit) {
        policyListeners -= listener
    }

    fun updateEngineHealth(health: EngineHealth): EngineHealth = updateEngineHealth { health }

    fun updateEngineHealth(transform: (EngineHealth) -> EngineHealth): EngineHealth = synchronized(lock) {
        val next = transform(_engineHealth.value)
        _engineHealth.value = next
        _state.value = _state.value.copy(engineHealth = next)
        next
    }

    fun onExternalQsdStarted(
        sessionId: String,
        clientName: String,
        codec: String,
        mode: String,
        width: Int,
        height: Int,
        fps: Int,
        audioEnabled: Boolean,
    ): Boolean {
        val effects: PendingSideEffects? = synchronized(lock) {
            val current = _state.value
            if (
                current.isBusy &&
                current.sessionId != sessionId &&
                config.security.preemptionPolicy == "first_locked"
            ) {
                return@synchronized null
            }

            val actions = mutableListOf<() -> Unit>()
            var policyNotification: Pair<String?, String>? = null
            val preserveFirstFrame = current.sessionId == sessionId

            if (current.sessionId != sessionId) {
                cancelGraceJobLocked()
                pendingChallenge = null
                actions += buildStopActiveActionsLocked(
                    current = current,
                    reason = "preempted_by_qsd",
                    clearExternalBusyOnExternalStop = true,
                )
                if (current.isBusy) {
                    policyNotification = rotateDynamicPinForTerminatedSessionLocked(current.sessionId)
                }
                activeSessionToken = null
            }

            val nextGeneration = if (current.sessionId != sessionId) {
                allocateMediaGenerationLocked()
            } else {
                current.mediaGeneration.takeIf { it > 0L } ?: allocateMediaGenerationLocked()
            }

            _state.value = CastSessionSnapshot(
                state = CastState.CASTING_QSD,
                sessionId = sessionId,
                activeCaster = clientName,
                activeMode = mode,
                width = width,
                height = height,
                fps = fps,
                audioEnabled = audioEnabled,
                activePin = currentRequiredPinLocked(),
                videoCodec = codec,
                videoWidth = width,
                videoHeight = height,
                engineHealth = _engineHealth.value,
                hasFirstFrame = if (preserveFirstFrame) current.hasFirstFrame else false,
                appInForeground = appInForeground,
                mediaGeneration = nextGeneration,
            )
            publishMdnsIfNeeded()
            PendingSideEffects(actions = actions, policyNotification = policyNotification)
        }
        if (effects == null) return false
        runSideEffects(effects)
        return true
    }

    fun onExternalQsdModeSwitched(
        sessionId: String,
        mode: String,
        width: Int,
        height: Int,
        fps: Int,
    ): Boolean = synchronized(lock) {
        val current = _state.value
        if (
            current.sessionId != sessionId ||
            (current.state != CastState.CASTING_QSD && current.state != CastState.RECONNECT_GRACE)
        ) {
            return@synchronized false
        }
        _state.value = current.copy(
            activeMode = mode,
            width = width,
            height = height,
            videoWidth = width,
            videoHeight = height,
            fps = fps,
        )
        true
    }

    fun onExternalQsdAudioChanged(
        sessionId: String,
        enabled: Boolean,
    ): Boolean = synchronized(lock) {
        val current = _state.value
        if (
            current.sessionId != sessionId ||
            (current.state != CastState.CASTING_QSD && current.state != CastState.RECONNECT_GRACE)
        ) {
            return@synchronized false
        }
        _state.value = current.copy(audioEnabled = enabled)
        true
    }

    fun onExternalQsdGraceStarted(
        sessionId: String,
        remainingSec: Int,
    ): Boolean = synchronized(lock) {
        val current = _state.value
        if (
            current.sessionId != sessionId ||
            (current.state != CastState.CASTING_QSD && current.state != CastState.RECONNECT_GRACE)
        ) {
            return@synchronized false
        }
        cancelGraceJobLocked()
        val initialRemaining = remainingSec.coerceAtLeast(0)
        _state.value = current.copy(
            state = CastState.RECONNECT_GRACE,
            graceRemainingSec = initialRemaining,
        )
        if (initialRemaining > 0) {
            graceJob = scope.launch {
                var remaining = initialRemaining
                while (remaining > 0) {
                    delay(1_000L)
                    remaining -= 1
                    val keepGoing = synchronized(lock) {
                        val snap = _state.value
                        if (snap.state != CastState.RECONNECT_GRACE || snap.sessionId != sessionId) {
                            false
                        } else {
                            _state.value = snap.copy(graceRemainingSec = remaining)
                            true
                        }
                    }
                    if (!keepGoing) return@launch
                }
            }
        }
        true
    }

    fun onExternalQsdResumed(sessionId: String): Boolean = synchronized(lock) {
        val current = _state.value
        if (
            current.sessionId != sessionId ||
            (current.state != CastState.RECONNECT_GRACE && current.state != CastState.CASTING_QSD)
        ) {
            return@synchronized false
        }
        cancelGraceJobLocked()
        _state.value = current.copy(
            state = CastState.CASTING_QSD,
            graceRemainingSec = 0,
        )
        true
    }

    fun onExternalQsdEnded(sessionId: String, reason: String = "client_bye"): Boolean {
        val effects: PendingSideEffects? = synchronized(lock) {
            val current = _state.value
            if (current.sessionId != sessionId) return@synchronized null
            cancelGraceJobLocked()
            activeSessionToken = null
            val policyNotification = rotateDynamicPinForTerminatedSessionLocked(sessionId)
            _state.value = idleSnapshotLocked()
            publishMdnsIfNeeded()
            PendingSideEffects(
                actions = listOf { engineSink.onSessionEnded(sessionId, reason) },
                policyNotification = policyNotification,
            )
        }
        if (effects == null) return false
        runSideEffects(effects)
        return true
    }

    fun requestQsdSession(request: IncomingQsdSession): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val current = _state.value
            if (current.isBusy && config.security.preemptionPolicy == "first_locked") {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }

            if (config.security.castPinEnabled) {
                val expectedPin = currentRequiredPinLocked() ?: dynamicPinGenerator().also { dynamicPin = it }
                val nonce = nonceGenerator()
                val challengeId = PinAuth.generateToken("chal")
                pendingChallenge = PendingPinChallenge(
                    challengeId = challengeId,
                    nonce = nonce,
                    expectedPin = expectedPin,
                    request = request,
                )
                if (!current.isBusy) {
                    _state.value = CastSessionSnapshot(
                        state = CastState.PIN_CHALLENGE,
                        activeCaster = request.clientName,
                        activePin = expectedPin,
                        engineHealth = _engineHealth.value,
                        hasFirstFrame = false,
                        appInForeground = appInForeground,
                    )
                }
                return@synchronized SessionAdmission.PinChallenge(
                    challengeId = challengeId,
                    nonce = nonce,
                    displayedPin = expectedPin,
                ) to PendingSideEffects()
            }

            admitQsdLocked(request)
        }
        runSideEffects(effects)
        return admission
    }

    fun verifyPin(challengeId: String, pinHmacHex: String): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val pending = pendingChallenge
            if (pending == null || pending.challengeId != challengeId) {
                if (_state.value.state == CastState.PIN_CHALLENGE) {
                    _state.value = idleSnapshotLocked()
                }
                return@synchronized SessionAdmission.Rejected(code = "INVALID_PIN") to PendingSideEffects()
            }
            pendingChallenge = null

            val ok = PinAuth.verifyHmac(pending.nonce, pending.expectedPin, pinHmacHex)
            if (!ok) {
                if (_state.value.state == CastState.PIN_CHALLENGE) {
                    _state.value = idleSnapshotLocked()
                }
                return@synchronized SessionAdmission.Rejected(code = "INVALID_PIN") to PendingSideEffects()
            }

            val current = _state.value
            if (current.isBusy && config.security.preemptionPolicy == "first_locked") {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }
            admitQsdLocked(pending.request)
        }
        runSideEffects(effects)
        return admission
    }

    fun requestAirPlayMirror(
        deviceName: String,
        codec: String = "h264",
        width: Int = 0,
        height: Int = 0,
        upgradingAudioSession: String? = null,
    ): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val current = _state.value
            // Audio and video from the same SETUP must not tear down their own RTP connection.
            val upgrading = current.state == CastState.CASTING_AP_AUDIO &&
                upgradingAudioSession != null && current.sessionId == upgradingAudioSession
            if (!upgrading && current.isBusy && config.security.preemptionPolicy == "first_locked") {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }
            val displaced = if (upgrading) PendingSideEffects() else displaceActiveLocked(
                newCaster = deviceName,
                reasonForAirPlay = "preempted_by_ap_mirror",
                clearExternalBusyOnAirPlayStop = false,
            )

            val sessionId = PinAuth.generateToken("ap-mir")
            val generation = allocateMediaGenerationLocked()
            activeSessionToken = null
            _state.value = CastSessionSnapshot(
                state = CastState.CASTING_AP_MIRROR,
                sessionId = sessionId,
                activeCaster = deviceName,
                activeMode = "airplay_mirror",
                width = width,
                height = height,
                activePin = currentRequiredPinLocked(),
                videoCodec = codec,
                videoWidth = width,
                videoHeight = height,
                engineHealth = _engineHealth.value,
                hasFirstFrame = false,
                appInForeground = appInForeground,
                mediaGeneration = generation,
            )
            publishMdnsIfNeeded()
            val allActions = displaced.actions + listOf { engineSink.onExternalBusyChanged(deviceName) }
            SessionAdmission.Admitted(
                sessionId = sessionId,
                sessionToken = "",
                selectedCodec = codec,
                udpMediaPort = udpMediaPort,
                gracePeriodSec = 0,
                mediaGeneration = generation,
            ) to displaced.copy(actions = allActions)
        }
        runSideEffects(effects)
        return admission
    }

    fun updateAirPlayMirrorFormat(
        sessionId: String,
        codec: String,
        width: Int,
        height: Int,
    ): Boolean = synchronized(lock) {
        val current = _state.value
        if (current.sessionId != sessionId || current.state != CastState.CASTING_AP_MIRROR) {
            return@synchronized false
        }
        val nextW = if (width > 0) width else current.width
        val nextH = if (height > 0) height else current.height
        _state.value = current.copy(
            videoCodec = codec,
            width = nextW,
            height = nextH,
            videoWidth = nextW,
            videoHeight = nextH,
        )
        true
    }

    fun requestDlnaVideo(
        deviceName: String,
        mediaUrl: String,
        existingSessionId: String? = null,
    ): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val current = _state.value
            if (
                current.isBusy &&
                config.security.preemptionPolicy == "first_locked" &&
                (existingSessionId == null || current.sessionId != existingSessionId)
            ) {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }

            if (
                existingSessionId != null &&
                current.sessionId == existingSessionId &&
                current.state == CastState.CASTING_AP_VIDEO
            ) {
                val generation = allocateMediaGenerationLocked()
                _state.value = current.copy(
                    activeCaster = deviceName,
                    activeMode = "dlna_video",
                    activeMediaUrl = mediaUrl,
                    activeMediaStartPositionSec = 0.0,
                    hasFirstFrame = false,
                    mediaGeneration = generation,
                )
                publishMdnsIfNeeded()
                return@synchronized SessionAdmission.Admitted(
                    sessionId = existingSessionId,
                    sessionToken = "",
                    selectedCodec = "dlna",
                    udpMediaPort = udpMediaPort,
                    gracePeriodSec = 0,
                    mediaGeneration = generation,
                ) to PendingSideEffects(
                    actions = listOf { engineSink.onExternalBusyChanged(deviceName) },
                )
            }

            val displaced = displaceActiveLocked(
                newCaster = deviceName,
                reasonForAirPlay = "preempted_by_dlna_video",
                clearExternalBusyOnAirPlayStop = false,
            )

            val sessionId = PinAuth.generateToken("dlna-vid")
            val generation = allocateMediaGenerationLocked()
            activeSessionToken = null
            _state.value = CastSessionSnapshot(
                state = CastState.CASTING_AP_VIDEO,
                sessionId = sessionId,
                activeCaster = deviceName,
                activeMode = "dlna_video",
                activeMediaUrl = mediaUrl,
                activeMediaStartPositionSec = 0.0,
                activePin = currentRequiredPinLocked(),
                engineHealth = _engineHealth.value,
                hasFirstFrame = false,
                appInForeground = appInForeground,
                mediaGeneration = generation,
            )
            publishMdnsIfNeeded()
            val allActions = displaced.actions + listOf { engineSink.onExternalBusyChanged(deviceName) }
            SessionAdmission.Admitted(
                sessionId = sessionId,
                sessionToken = "",
                selectedCodec = "dlna",
                udpMediaPort = udpMediaPort,
                gracePeriodSec = 0,
                mediaGeneration = generation,
            ) to displaced.copy(actions = allActions)
        }
        runSideEffects(effects)
        return admission
    }

    fun requestAirPlayVideo(
        deviceName: String,
        mediaUrl: String,
        startPositionSec: Double = 0.0,
    ): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val current = _state.value
            if (current.isBusy && config.security.preemptionPolicy == "first_locked") {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }
            val displaced = displaceActiveLocked(
                newCaster = deviceName,
                reasonForAirPlay = "preempted_by_ap_video",
                clearExternalBusyOnAirPlayStop = false,
            )

            val sessionId = PinAuth.generateToken("ap-vid")
            val generation = allocateMediaGenerationLocked()
            activeSessionToken = null
            _state.value = CastSessionSnapshot(
                state = CastState.CASTING_AP_VIDEO,
                sessionId = sessionId,
                activeCaster = deviceName,
                activeMode = "airplay_video",
                activeMediaUrl = mediaUrl,
                activeMediaStartPositionSec = startPositionSec,
                activePin = currentRequiredPinLocked(),
                engineHealth = _engineHealth.value,
                hasFirstFrame = false,
                appInForeground = appInForeground,
                mediaGeneration = generation,
            )
            publishMdnsIfNeeded()
            val allActions = displaced.actions + listOf { engineSink.onExternalBusyChanged(deviceName) }
            SessionAdmission.Admitted(
                sessionId = sessionId,
                sessionToken = "",
                selectedCodec = "hls",
                udpMediaPort = udpMediaPort,
                gracePeriodSec = 0,
                mediaGeneration = generation,
            ) to displaced.copy(actions = allActions)
        }
        runSideEffects(effects)
        return admission
    }

    fun requestAirPlayAudio(
        deviceName: String,
    ): SessionAdmission {
        val (admission, effects) = synchronized(lock) {
            val current = _state.value
            if (current.isBusy && config.security.preemptionPolicy == "first_locked") {
                return@synchronized SessionAdmission.Rejected(
                    code = "BUSY_LOCKED",
                    currentCaster = current.activeCaster,
                ) to PendingSideEffects()
            }
            val displaced = displaceActiveLocked(
                newCaster = deviceName,
                reasonForAirPlay = "preempted_by_ap_audio",
                clearExternalBusyOnAirPlayStop = false,
            )

            val sessionId = PinAuth.generateToken("ap-aud")
            val generation = allocateMediaGenerationLocked()
            activeSessionToken = null
            _state.value = CastSessionSnapshot(
                state = CastState.CASTING_AP_AUDIO,
                sessionId = sessionId,
                activeCaster = deviceName,
                activeMode = "airplay_audio",
                activePin = currentRequiredPinLocked(),
                engineHealth = _engineHealth.value,
                hasFirstFrame = false,
                appInForeground = appInForeground,
                mediaGeneration = generation,
            )
            publishMdnsIfNeeded()
            val allActions = displaced.actions + listOf { engineSink.onExternalBusyChanged(deviceName) }
            SessionAdmission.Admitted(
                sessionId = sessionId,
                sessionToken = "",
                selectedCodec = "alac",
                udpMediaPort = udpMediaPort,
                gracePeriodSec = 0,
                mediaGeneration = generation,
            ) to displaced.copy(actions = allActions)
        }
        runSideEffects(effects)
        return admission
    }

    fun switchQsdMode(
        sessionId: String,
        mode: String,
        width: Int,
        height: Int,
        fps: Int,
    ): Boolean = synchronized(lock) {
        val current = _state.value
        if (current.state != CastState.CASTING_QSD || current.sessionId != sessionId) {
            return@synchronized false
        }
        _state.value = current.copy(
            activeMode = mode,
            width = width,
            height = height,
            videoWidth = width,
            videoHeight = height,
            fps = fps,
        )
        true
    }

    fun setQsdAudio(sessionId: String, enabled: Boolean): Boolean = synchronized(lock) {
        val current = _state.value
        if (current.state != CastState.CASTING_QSD || current.sessionId != sessionId) {
            return@synchronized false
        }
        _state.value = current.copy(audioEnabled = enabled)
        true
    }

    fun onQsdConnectionLost(sessionId: String): Boolean = synchronized(lock) {
        val current = _state.value
        if (current.state != CastState.CASTING_QSD || current.sessionId != sessionId) {
            return@synchronized false
        }
        cancelGraceJobLocked()
        _state.value = current.copy(
            state = CastState.RECONNECT_GRACE,
            graceRemainingSec = gracePeriodSec,
        )
        graceJob = scope.launch {
            var remaining = gracePeriodSec
            while (remaining > 0) {
                delay(1_000L)
                remaining -= 1
                var expiredEffects: PendingSideEffects? = null
                synchronized(lock) {
                    val snap = _state.value
                    if (snap.state != CastState.RECONNECT_GRACE || snap.sessionId != sessionId) {
                        return@launch
                    }
                    if (remaining > 0) {
                        _state.value = snap.copy(graceRemainingSec = remaining)
                    } else {
                        activeSessionToken = null
                        val policyNotification = rotateDynamicPinForTerminatedSessionLocked(sessionId)
                        _state.value = idleSnapshotLocked()
                        publishMdnsIfNeeded()
                        expiredEffects = PendingSideEffects(
                            actions = listOf { engineSink.onSessionEnded(sessionId, "grace_timeout") },
                            policyNotification = policyNotification,
                        )
                    }
                }
                if (expiredEffects != null) {
                    runSideEffects(expiredEffects!!)
                    return@launch
                }
            }
        }
        true
    }

    fun resumeQsdSession(sessionId: String, sessionToken: String): ResumeResult = synchronized(lock) {
        val current = _state.value
        val expectedToken = activeSessionToken
        if (
            current.state != CastState.RECONNECT_GRACE ||
            current.sessionId != sessionId ||
            expectedToken.isNullOrEmpty() ||
            expectedToken != sessionToken
        ) {
            return@synchronized ResumeResult.Rejected
        }
        cancelGraceJobLocked()
        _state.value = current.copy(
            state = CastState.CASTING_QSD,
            graceRemainingSec = 0,
        )
        ResumeResult.Resumed
    }

    fun endSession(
        sessionId: String,
        reason: String = "client_bye",
        expectedMediaGeneration: Long? = null,
    ): Boolean {
        val effects: PendingSideEffects? = synchronized(lock) {
            val current = _state.value
            if (current.sessionId != sessionId) return@synchronized null
            if (expectedMediaGeneration != null && current.mediaGeneration != expectedMediaGeneration) {
                return@synchronized null
            }
            cancelGraceJobLocked()
            val wasAirPlay = current.state.isAirPlay()
            activeSessionToken = null
            val policyNotification = rotateDynamicPinForTerminatedSessionLocked(sessionId)
            _state.value = idleSnapshotLocked()
            publishMdnsIfNeeded()
            val actions = mutableListOf<() -> Unit>()
            actions += { engineSink.onSessionEnded(sessionId, reason) }
            if (wasAirPlay) {
                actions += { engineSink.onExternalBusyChanged(null) }
            }
            PendingSideEffects(actions = actions, policyNotification = policyNotification)
        }
        if (effects == null) return false
        runSideEffects(effects)
        return true
    }

    fun forceDisconnect(): Boolean {
        val effects = synchronized(lock) { disconnectLocked(_state.value) } ?: return false
        runSideEffects(effects)
        return true
    }

    private fun disconnectLocked(current: CastSessionSnapshot): PendingSideEffects? {
        if (current.state == CastState.IDLE) return null
        cancelGraceJobLocked()
        pendingChallenge = null
        val actions = buildStopActiveActionsLocked(
            current = current,
            reason = "force_disconnect",
            clearExternalBusyOnExternalStop = true,
            qsdAction = { id -> engineSink.onSessionEnded(id, "force_disconnect") },
        )
        activeSessionToken = null
        val policyNotification = if (current.isBusy) {
            rotateDynamicPinForTerminatedSessionLocked(current.sessionId)
        } else {
            null
        }
        _state.value = idleSnapshotLocked()
        publishMdnsIfNeeded()
        return PendingSideEffects(actions = actions, policyNotification = policyNotification)
    }

    fun onConfigUpdated(newConfig: QuickScreenConfig) {
        val policyNotification: Pair<String?, String>? = synchronized(lock) {
            val prevConfig = config
            config = newConfig.clamped()
            if (!config.security.castPinEnabled) {
                dynamicPin = null
            } else if (config.security.castPinMode == "dynamic") {
                val switchedToDynamic = !prevConfig.security.castPinEnabled || prevConfig.security.castPinMode != "dynamic"
                if (dynamicPin == null || switchedToDynamic) {
                    dynamicPin = dynamicPinGenerator()
                }
            }
            val nextPin = currentRequiredPinLocked()
            val nextPreemption = config.security.preemptionPolicy
            _activePinFlow.value = nextPin
            val current = _state.value
            if (current.state != CastState.PIN_CHALLENGE && current.activePin != nextPin) {
                _state.value = current.copy(activePin = nextPin)
            }
            publishMdnsIfNeeded()
            if (nextPin != lastNotifiedPin || nextPreemption != lastNotifiedPreemptionPolicy) {
                lastNotifiedPin = nextPin
                lastNotifiedPreemptionPolicy = nextPreemption
                nextPin to nextPreemption
            } else {
                null
            }
        }
        if (policyNotification != null) {
            notifyPolicyListeners(policyNotification.first, policyNotification.second)
        }
        // A single patch may enable both mandating a PIN and accepting diagnostics.
        // Publish diagnostic permission only after the receiver gets its new PIN.
        _diagnosticsEnabled.value = synchronized(lock) { config.security.diagnosticsEnabled }
    }

    private fun runSideEffects(effects: PendingSideEffects) {
        for (action in effects.actions) {
            action()
        }
        effects.policyNotification?.let { (pin, policy) ->
            notifyPolicyListeners(pin, policy)
        }
    }

    private fun rotateDynamicPinForTerminatedSessionLocked(sessionId: String?): Pair<String?, String>? {
        if (sessionId.isNullOrBlank()) return null
        if (sessionId in rotatedSessionIds) return null
        rotatedSessionIds.addLast(sessionId)
        while (rotatedSessionIds.size > MAX_ROTATED_SESSION_IDS) {
            rotatedSessionIds.removeFirst()
        }
        if (!config.security.castPinEnabled || config.security.castPinMode != "dynamic") {
            return null
        }
        val nextPin = dynamicPinGenerator()
        dynamicPin = nextPin
        _activePinFlow.value = nextPin
        lastNotifiedPin = nextPin
        lastNotifiedPreemptionPolicy = config.security.preemptionPolicy
        return nextPin to config.security.preemptionPolicy
    }

    private fun currentRequiredPinLocked(): String? {
        if (!config.security.castPinEnabled) return null
        return if (config.security.castPinMode == "static") {
            config.security.castPinStatic
        } else {
            dynamicPin ?: dynamicPinGenerator().also { dynamicPin = it }
        }
    }

    private fun idleSnapshotLocked(): CastSessionSnapshot = CastSessionSnapshot(
        state = CastState.IDLE,
        activePin = currentRequiredPinLocked(),
        engineHealth = _engineHealth.value,
        hasFirstFrame = false,
        appInForeground = appInForeground,
    )

    private fun notifyPolicyListeners(requiredPin: String?, preemptionPolicy: String) {
        engineSink.onPolicyChanged(requiredPin, preemptionPolicy)
        for (listener in policyListeners) {
            listener(requiredPin, preemptionPolicy)
        }
    }

    private fun admitQsdLocked(request: IncomingQsdSession): Pair<SessionAdmission.Admitted, PendingSideEffects> {
        val displaced = displaceActiveLocked(
            newCaster = request.clientName,
            reasonForAirPlay = "preempted_by_qsd",
            clearExternalBusyOnAirPlayStop = true,
        )
        val sessionId = PinAuth.generateToken("sess")
        val token = PinAuth.generateToken("tok")
        val requestedCodecs = normalizeSupportedCodecs(request.supportedCodecs)
        val codec = currentSupportedCodecs.firstOrNull { it in requestedCodecs }
            ?: currentSupportedCodecs.firstOrNull()
            ?: "h264"
        val generation = allocateMediaGenerationLocked()
        activeSessionToken = token
        _state.value = CastSessionSnapshot(
            state = CastState.CASTING_QSD,
            sessionId = sessionId,
            activeCaster = request.clientName,
            activeMode = request.desiredMode,
            width = request.width,
            height = request.height,
            fps = request.fps,
            audioEnabled = request.audioEnabled,
            activePin = currentRequiredPinLocked(),
            videoCodec = codec,
            videoWidth = request.width,
            videoHeight = request.height,
            engineHealth = _engineHealth.value,
            hasFirstFrame = false,
            appInForeground = appInForeground,
            mediaGeneration = generation,
        )
        publishMdnsIfNeeded()
        return SessionAdmission.Admitted(
            sessionId = sessionId,
            sessionToken = token,
            selectedCodec = codec,
            udpMediaPort = udpMediaPort,
            gracePeriodSec = gracePeriodSec,
            mediaGeneration = generation,
        ) to displaced
    }

    private fun displaceActiveLocked(
        newCaster: String,
        reasonForAirPlay: String,
        clearExternalBusyOnAirPlayStop: Boolean,
    ): PendingSideEffects {
        val current = _state.value
        cancelGraceJobLocked()
        val actions = buildStopActiveActionsLocked(
            current = current,
            reason = reasonForAirPlay,
            clearExternalBusyOnExternalStop = clearExternalBusyOnAirPlayStop,
            qsdAction = { id -> engineSink.onPreemptQsd(id, newCaster) },
        )
        val policyNotification = if (current.isBusy) {
            rotateDynamicPinForTerminatedSessionLocked(current.sessionId)
        } else {
            null
        }
        activeSessionToken = null
        return PendingSideEffects(actions = actions, policyNotification = policyNotification)
    }

    private fun buildStopActiveActionsLocked(
        current: CastSessionSnapshot,
        reason: String,
        clearExternalBusyOnExternalStop: Boolean,
        qsdAction: ((sessionId: String) -> Unit)? = null,
    ): List<() -> Unit> {
        val actions = mutableListOf<() -> Unit>()
        when (current.state) {
            CastState.CASTING_QSD, CastState.RECONNECT_GRACE -> {
                val id = current.sessionId
                if (id != null && qsdAction != null) {
                    actions += { qsdAction(id) }
                }
            }
            CastState.CASTING_AP_MIRROR -> {
                actions += { engineSink.onStopAirPlayMirror(reason) }
                if (clearExternalBusyOnExternalStop) {
                    actions += { engineSink.onExternalBusyChanged(null) }
                }
            }
            CastState.CASTING_AP_VIDEO -> {
                if (current.activeMode == "dlna_video") {
                    actions += { engineSink.onStopDlnaVideo(reason) }
                } else {
                    actions += { engineSink.onStopAirPlayVideo(reason) }
                }
                if (clearExternalBusyOnExternalStop) {
                    actions += { engineSink.onExternalBusyChanged(null) }
                }
            }
            CastState.CASTING_AP_AUDIO -> {
                actions += { engineSink.onStopAirPlayAudio(reason) }
                if (clearExternalBusyOnExternalStop) {
                    actions += { engineSink.onExternalBusyChanged(null) }
                }
            }
            CastState.PIN_CHALLENGE, CastState.IDLE -> Unit
        }
        return actions
    }

    private fun CastState.isAirPlay(): Boolean =
        this == CastState.CASTING_AP_MIRROR ||
            this == CastState.CASTING_AP_VIDEO ||
            this == CastState.CASTING_AP_AUDIO

    private fun cancelGraceJobLocked() {
        graceJob?.cancel()
        graceJob = null
    }

    private fun allocateMediaGenerationLocked(): Long {
        nextMediaGeneration += 1L
        return nextMediaGeneration
    }

    private fun publishMdnsIfNeeded(force: Boolean = false) {
        val broadcastName = config.resolvedBroadcastName()
        val txt = linkedMapOf(
            "v" to "1",
            "id" to config.deviceId,
            "room" to config.room.roomName,
            "org" to config.brand.companyName,
            "codecs" to currentSupportedCodecs.joinToString(","),
            "max_res" to currentMaxResolution,
            "pin" to if (config.security.castPinEnabled) "1" else "0",
            "busy" to if (_state.value.isBusy) "1" else "0",
            "preempt" to if (config.security.preemptionPolicy == "first_locked") "lock" else "last",
            "ver" to appVersion,
        )
        outputPixels?.let { txt["display_px"] = it }
        if (currentCodecCapabilities.isNotBlank()) {
            txt["codec_caps"] = currentCodecCapabilities
        }
        if (force || broadcastName != lastBroadcastName || txt != lastPublishedTxt) {
            lastBroadcastName = broadcastName
            lastPublishedTxt = txt
            mdnsAdvertiser.publish(broadcastName, txt)
        }
    }

    companion object {
        private const val MAX_ROTATED_SESSION_IDS = 32
        private val DEFAULT_SUPPORTED_CODECS = listOf("h265", "h264")

        private fun normalizeSupportedCodecs(codecs: List<String>): List<String> =
            codecs.mapNotNull { raw ->
                raw.trim().lowercase(Locale.US).takeIf { it.isNotEmpty() }
            }.distinct()
    }
}
