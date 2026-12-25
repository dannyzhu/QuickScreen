package com.quickscreen.tv

import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.hardware.display.DisplayManager
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import android.view.KeyEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import com.quickscreen.tv.airplay.AirPlayVideoPlayerScreen
import com.quickscreen.tv.airplay.ExoVideoDiagnostics
import com.quickscreen.tv.airplay.HlsRemoteCommand
import com.quickscreen.tv.config.QuickConnectCode
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.dlna.DlnaRemoteCommand
import com.quickscreen.tv.media.DisplayModeCandidate
import com.quickscreen.tv.media.selectBestHdmiDisplayMode
import com.quickscreen.tv.service.ActiveRuntime
import com.quickscreen.tv.service.QuickScreenForegroundService
import com.quickscreen.tv.ui.AutoStartOverlayPermissionOverlay
import com.quickscreen.tv.ui.CastVideoSurfaceScreen
import com.quickscreen.tv.ui.DiagnosticsHudOverlay
import com.quickscreen.tv.ui.ManagedPairingApprovalOverlay
import com.quickscreen.tv.ui.QuickScreenUiState
import com.quickscreen.tv.ui.RemoteAdminDrawer
import com.quickscreen.tv.config.WallpaperItem
import com.quickscreen.tv.ui.prepareStandbyPhotos
import com.quickscreen.tv.ui.standbySlides
import com.quickscreen.tv.ui.StandbyDisplay
import com.quickscreen.tv.ui.StandbyScreen
import com.quickscreen.tv.ui.TransientOsdToast
import com.quickscreen.tv.ui.TvDiagnosticsCollector
import com.quickscreen.tv.ui.TvDiagnosticsSnapshot
import com.quickscreen.tv.ui.computeLissajousShift
import com.quickscreen.tv.ui.computeRightRegionLuminance
import com.quickscreen.tv.update.TvUpdates
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.roundToInt

internal fun shouldPromptOverlayPermissionForAutoStart(
    sdkInt: Int,
    previousAutoStart: Boolean,
    nextAutoStart: Boolean,
    canDrawOverlays: Boolean,
    alreadyPromptedInCurrentEnableCycle: Boolean,
): Boolean {
    if (sdkInt < Build.VERSION_CODES.Q) return false
    if (canDrawOverlays) return false
    if (alreadyPromptedInCurrentEnableCycle) return false
    return !previousAutoStart && nextAutoStart
}

// FLAG_KEEP_SCREEN_ON belongs to the visible activity. Never hold a service wake lock.
internal fun shouldKeepScreenOn(state: CastState, keepStandbyOn: Boolean): Boolean =
    state != CastState.IDLE || keepStandbyOn

class MainActivity : ComponentActivity() {

    private val drawerOpenState = mutableStateOf(false)
    private val displayModeRefreshTick = mutableLongStateOf(0L)
    private val showOverlayPermissionGuideState = mutableStateOf(false)
    private val canDrawOverlaysState = mutableStateOf(true)
    private val pendingOverlayToastState = mutableStateOf<String?>(null)
    private var awaitingOverlayPermissionReturn: Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        canDrawOverlaysState.value = isOverlayPermissionGranted()
        startReceiverService()
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        applyImmersiveFullscreen()
        applyPreferredHdmiDisplayMode()

        setContent {
            val scope = rememberCoroutineScope()
            var service by remember { mutableStateOf(ActiveRuntime.service) }
            LaunchedEffect(Unit) {
                while (service == null) {
                    service = ActiveRuntime.service
                    delay(100L)
                }
            }

            val svc = service
            if (svc != null) {
                LaunchedEffect(svc) {
                    if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                        svc.coordinator.updateAppForeground(true)
                    }
                    svc.refreshDisplayResolution()
                }

                val cfg by svc.configRepository.configFlow.collectAsState()
                val preview by svc.webServer.liveBrandPreview.collectAsState()
                val session by svc.coordinator.state.collectAsState()
                val airplayAvail by svc.uxPlayBridge.availability.collectAsState()
                val decoderVideoSize by svc.videoDecoder.videoSize.collectAsState()
                val pendingPairingRequests by svc.pairingRegistry.pendingRequests.collectAsState()
                val approvedPairingSessions by svc.pairingRegistry.approvedSessions.collectAsState()

                var tempQr by remember { mutableStateOf(false) }
                var osdToast by remember { mutableStateOf<String?>(null) }
                val updates = remember(svc) { TvUpdates(svc) }
                LaunchedEffect(updates.automatic, updates.download, session.appInForeground, session.isBusy) {
                    if (updates.automatic && session.appInForeground && !session.isBusy) {
                        delay(15_000L)
                        while (true) {
                            updates.check(false) { osdToast = it }
                            delay(900_000L)
                        }
                    }
                }
                var shiftTick by remember { mutableLongStateOf(0L) }
                var lanIp by remember { mutableStateOf(QuickScreenForegroundService.detectLanIpv4()) }
                var networkInfo by remember {
                    mutableStateOf(
                        QuickScreenForegroundService.detectNetworkConnectionInfo(this@MainActivity, lanIp),
                    )
                }
                var activeDisplaySpec by remember(svc) {
                    mutableStateOf(detectActiveDisplaySpec(svc))
                }
                val mediaDir = remember { File(filesDir, "media") }
                val photoDir = remember { File(cacheDir, "standby-v2") }
                val usePhotos = cfg.display.layout == "immersive" &&
                    cfg.wallpapers.items.all { it.file.startsWith("builtin://") }
                val photos by produceState<List<WallpaperItem>>(emptyList(), usePhotos) {
                    if (usePhotos) value = withContext(Dispatchers.IO) {
                        prepareStandbyPhotos(photoDir) { assets.open(it) }
                    }
                }
                val wallpaperDir = if (usePhotos) photoDir else mediaDir
                val displayConfig = remember(cfg, photos) {
                    val slides = standbySlides(cfg.display.layout, cfg.wallpapers.items, photos)
                    cfg.copy(wallpapers = cfg.wallpapers.copy(items = slides))
                }
                var activeWallpaperFile by remember { mutableStateOf<String?>(null) }
                var sampledLuminance by remember { mutableStateOf(0.2f) }
                // Discard the previous sample synchronously on a handoff, including a
                // reconnect that keeps the session ID but negotiates different ports.
                val diagnosticsCollector = remember(
                    svc, cfg.system.showDiagnosticsHud, session.state, session.sessionId,
                    session.mediaGeneration, session.audioEnabled,
                ) { TvDiagnosticsCollector(applicationContext) }
                var diagnosticsSnapshot by remember(diagnosticsCollector) { mutableStateOf<TvDiagnosticsSnapshot?>(null) }
                var latestExoDiagnostics by remember { mutableStateOf<ExoVideoDiagnostics?>(null) }

                // Auto-hide temporary QR after 60 seconds
                LaunchedEffect(tempQr) {
                    if (tempQr) {
                        delay(60_000L)
                        tempQr = false
                    }
                }

                // Auto-hide transient OSD toast after 3.5 seconds when triggered by actions
                LaunchedEffect(osdToast) {
                    if (!osdToast.isNullOrBlank()) {
                        delay(3_500L)
                        osdToast = null
                    }
                }

                // Surface activity-level overlay permission status toasts inside Compose OSD
                LaunchedEffect(pendingOverlayToastState.value) {
                    val toast = pendingOverlayToastState.value
                    if (!toast.isNullOrBlank()) {
                        osdToast = toast
                        pendingOverlayToastState.value = null
                    }
                }

                // FR-TV-15: Guide Android 10+ users to grant overlay permission on first auto-start enable
                val bootPrefs = remember { getSharedPreferences(BOOT_PREFS_NAME, Context.MODE_PRIVATE) }
                var lastObservedAutoStart by remember { mutableStateOf<Boolean?>(null) }
                LaunchedEffect(cfg.system.autoStartOnBoot) {
                    val prev = lastObservedAutoStart
                    val next = cfg.system.autoStartOnBoot
                    lastObservedAutoStart = next
                    if (!next) {
                        bootPrefs.edit().putBoolean(KEY_OVERLAY_PROMPTED_FOR_AUTOSTART, false).apply()
                        showOverlayPermissionGuideState.value = false
                        return@LaunchedEffect
                    }
                    if (prev != null) {
                        val granted = isOverlayPermissionGranted()
                        canDrawOverlaysState.value = granted
                        val alreadyPrompted = bootPrefs.getBoolean(KEY_OVERLAY_PROMPTED_FOR_AUTOSTART, false)
                        if (
                            shouldPromptOverlayPermissionForAutoStart(
                                sdkInt = Build.VERSION.SDK_INT,
                                previousAutoStart = prev,
                                nextAutoStart = next,
                                canDrawOverlays = granted,
                                alreadyPromptedInCurrentEnableCycle = alreadyPrompted,
                            )
                        ) {
                            bootPrefs.edit().putBoolean(KEY_OVERLAY_PROMPTED_FOR_AUTOSTART, true).apply()
                            showOverlayPermissionGuideState.value = true
                        }
                    }
                }

                // Re-sample wallpaper right-region luminance whenever the active slideshow image changes
                LaunchedEffect(activeWallpaperFile, wallpaperDir, cfg.display.cardTheme) {
                    if (cfg.display.cardTheme == "auto") {
                        val file = activeWallpaperFile
                            ?.takeUnless { it.startsWith("builtin://") }
                            ?.let { File(wallpaperDir, it.removePrefix("media/")) }
                            ?.takeIf { it.isFile }
                        sampledLuminance = if (file != null) {
                            withContext(Dispatchers.IO) {
                                val opts = BitmapFactory.Options().apply { inSampleSize = 8 }
                                val bmp = BitmapFactory.decodeFile(file.absolutePath, opts)
                                try {
                                    bmp?.let(::computeRightRegionLuminance) ?: 0.2f
                                } finally {
                                    bmp?.recycle()
                                }
                            }
                        } else {
                            0.2f
                        }
                    }
                }

                // Keep the same flag through PIN entry, buffering and reconnects.
                val keepAwake = shouldKeepScreenOn(session.state, cfg.system.keepScreenOn)
                LaunchedEffect(keepAwake) {
                    if (keepAwake) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                }

                // 60-second OLED Lissajous pixel shift ticker
                LaunchedEffect(cfg.system.oledPixelShift) {
                    while (cfg.system.oledPixelShift) {
                        delay(60_000L)
                        shiftTick += 1L
                    }
                }

                // Instant (<1s) LAN & Wi-Fi reactivity via ConnectivityManager.NetworkCallback
                DisposableEffect(Unit) {
                    val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                    val callback = object : ConnectivityManager.NetworkCallback() {
                        private fun refreshNetwork() {
                            val nextIp = QuickScreenForegroundService.detectLanIpv4()
                            val nextInfo = QuickScreenForegroundService.detectNetworkConnectionInfo(
                                this@MainActivity,
                                nextIp,
                            )
                            runOnUiThread {
                                lanIp = nextIp
                                networkInfo = nextInfo
                            }
                        }

                        override fun onAvailable(network: Network) = refreshNetwork()
                        override fun onLost(network: Network) = refreshNetwork()
                        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) =
                            refreshNetwork()

                        override fun onCapabilitiesChanged(
                            network: Network,
                            networkCapabilities: NetworkCapabilities,
                        ) = refreshNetwork()
                    }
                    if (cm != null) {
                        runCatching {
                            cm.registerNetworkCallback(NetworkRequest.Builder().build(), callback)
                        }
                    }
                    onDispose {
                        if (cm != null) {
                            runCatching { cm.unregisterNetworkCallback(callback) }
                        }
                    }
                }

                // Instant reactivity to physical HDMI resolution / refresh-rate changes
                DisposableEffect(svc) {
                    val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                    val refreshDisplay = {
                        val nextSpec = detectActiveDisplaySpec(svc)
                        runOnUiThread { activeDisplaySpec = nextSpec }
                    }
                    val listener = object : DisplayManager.DisplayListener {
                        override fun onDisplayAdded(displayId: Int) = refreshDisplay()
                        override fun onDisplayRemoved(displayId: Int) = refreshDisplay()
                        override fun onDisplayChanged(displayId: Int) = refreshDisplay()
                    }
                    if (dm != null) {
                        runCatching {
                            dm.registerDisplayListener(listener, Handler(Looper.getMainLooper()))
                        }
                    }
                    onDispose {
                        if (dm != null) {
                            runCatching { dm.unregisterDisplayListener(listener) }
                        }
                    }
                }

                LaunchedEffect(svc, displayModeRefreshTick.longValue) {
                    activeDisplaySpec = detectActiveDisplaySpec(svc)
                }

                // 5-second fallback poll in case an interface IP, Wi-Fi info, or HDMI mode changes silently
                LaunchedEffect(svc) {
                    while (true) {
                        val nextIp = QuickScreenForegroundService.detectLanIpv4()
                        lanIp = nextIp
                        networkInfo = QuickScreenForegroundService.detectNetworkConnectionInfo(
                            this@MainActivity,
                            nextIp,
                        )
                        activeDisplaySpec = detectActiveDisplaySpec(svc)
                        delay(5_000L)
                    }
                }

                // 2.5-second transient OSD toast on cast session transitions
                LaunchedEffect(session.state, session.sessionId, session.activeMode) {
                    val modeLabel = when (session.activeMode) {
                        "extend" -> "扩展副屏"
                        "app_window" -> "应用窗口共享"
                        else -> "镜像屏幕"
                    }
                    val msg = when (session.state) {
                        CastState.CASTING_QSD -> "已连接 · $modeLabel"
                        CastState.CASTING_AP_MIRROR -> "AirPlay 镜像"
                        CastState.CASTING_AP_VIDEO -> if (session.activeMode == "dlna_video") {
                            "DLNA 视频投屏"
                        } else {
                            "AirPlay 视频直投"
                        }
                        else -> null
                    }
                    if (msg != null) {
                        osdToast = msg
                    }
                }

                val boundDirectPort = svc.boundDirectPort
                var decodedWallpaper by remember { mutableStateOf<Pair<Int, Int>?>(null) }
                var wallpaperHdrOutput by remember { mutableStateOf<String?>(null) }
                var glWallpaper by remember { mutableStateOf(false) }
                var uhdStandby by remember { mutableStateOf(false) }
                val uiState = QuickScreenUiState(
                    uhdStandby = uhdStandby,
                    glWallpaper = glWallpaper,
                    wallpaperHdrOutput = wallpaperHdrOutput,
                    wallpaperSource = activeWallpaperFile?.let { name ->
                        when {
                            name.endsWith(".hdr.jpg") -> "HEIC HDR"
                            name.endsWith(".heic.jpg") -> "HEIC SDR"
                            else -> null
                        }
                    },
                    decodedWallpaper = decodedWallpaper,
                    config = displayConfig,
                    preview = preview,
                    activePin = session.activePin,
                    isBusy = session.isBusy,
                    lanIp = lanIp,
                    webPort = svc.webServer.actualPort,
                    directPort = boundDirectPort,
                    directListening = svc.coreBridge.isListening,
                    airplayAvailability = airplayAvail,
                    quickCode = if (lanIp.isNotBlank()) QuickConnectCode.encodeOrNull(lanIp, boundDirectPort) else null,
                    appVersion = BuildConfig.VERSION_NAME,
                    sampledRightLuminance = sampledLuminance,
                    osdToastMessage = osdToast,
                    recoveryWarning = svc.configRepository.recoveryWarning,
                    remoteDrawerOpen = drawerOpenState.value,
                    temporaryShowQr = tempQr,
                    pixelShift = computeLissajousShift(shiftTick),
                    directCertSha256 = svc.coreBridge.certSha256,
                    pairingExpirationsMs = approvedPairingSessions.map { it.expiresAtMs },
                    displayWidth = activeDisplaySpec.first,
                    displayHeight = activeDisplaySpec.second,
                    displayRefreshHz = activeDisplaySpec.third,
                    networkInfo = networkInfo,
                )

                val latestUiState = androidx.compose.runtime.rememberUpdatedState(uiState)
                val latestExoState = androidx.compose.runtime.rememberUpdatedState(latestExoDiagnostics)

                LaunchedEffect(session.state) {
                    if (session.state != CastState.CASTING_AP_VIDEO) {
                        latestExoDiagnostics = null
                    }
                }

                // Zero-overhead diagnostics polling: only runs while show_diagnostics_hud is ON
                LaunchedEffect(diagnosticsCollector) {
                    if (!cfg.system.showDiagnosticsHud) {
                        diagnosticsSnapshot = null
                        return@LaunchedEffect
                    }
                    while (true) {
                        val snap = withContext(Dispatchers.IO) {
                            diagnosticsCollector.collect(
                                service = svc,
                                uiState = latestUiState.value,
                                exoDiag = latestExoState.value,
                            )
                        }
                        diagnosticsSnapshot = snap
                        delay(1_000L)
                    }
                }

                val negotiatedMime = when {
                    session.videoCodec.equals("h264", ignoreCase = true) ||
                        session.videoCodec.equals("avc", ignoreCase = true) -> MediaFormat.MIMETYPE_VIDEO_AVC
                    session.videoCodec.equals("h265", ignoreCase = true) ||
                        session.videoCodec.equals("hevc", ignoreCase = true) -> MediaFormat.MIMETYPE_VIDEO_HEVC
                    session.state == CastState.CASTING_QSD -> MediaFormat.MIMETYPE_VIDEO_HEVC
                    session.state == CastState.CASTING_AP_MIRROR -> svc.uxPlayBridge.activeVideoMime
                    else -> MediaFormat.MIMETYPE_VIDEO_AVC
                }
                val streamWidth = session.videoWidth.takeIf { it > 0 } ?: decoderVideoSize.first
                val streamHeight = session.videoHeight.takeIf { it > 0 } ?: decoderVideoSize.second

                // Dynamically reconfigure decoder if negotiated codec or resolution changes mid-session
                LaunchedEffect(session.state, negotiatedMime, streamWidth, streamHeight) {
                    when (session.state) {
                        CastState.CASTING_QSD -> {
                            svc.videoDecoder.updateStreamFormat(negotiatedMime, streamWidth, streamHeight)
                        }
                        CastState.CASTING_AP_MIRROR -> {
                            svc.videoDecoder.notifyStreamGeometryHint(negotiatedMime, streamWidth, streamHeight)
                        }
                        else -> Unit
                    }
                }

                Box(modifier = Modifier.fillMaxSize()) {
                    when (session.state) {
                        CastState.CASTING_QSD, CastState.CASTING_AP_MIRROR, CastState.RECONNECT_GRACE -> {
                            val surfaceVideoWidth = if (session.state == CastState.CASTING_AP_MIRROR && !session.hasFirstFrame) {
                                session.videoWidth.takeIf { it > 0 } ?: decoderVideoSize.first
                            } else {
                                decoderVideoSize.first.takeIf { it > 0 } ?: streamWidth
                            }
                            val surfaceVideoHeight = if (session.state == CastState.CASTING_AP_MIRROR && !session.hasFirstFrame) {
                                session.videoHeight.takeIf { it > 0 } ?: decoderVideoSize.second
                            } else {
                                decoderVideoSize.second.takeIf { it > 0 } ?: streamHeight
                            }
                            CastVideoSurfaceScreen(
                                loadingScalePct = cfg.display.loadingScalePct,
                                videoWidth = surfaceVideoWidth,
                                videoHeight = surfaceVideoHeight,
                                isGracePeriod = session.state == CastState.RECONNECT_GRACE,
                                graceRemainingSec = session.graceRemainingSec,
                                hasFirstFrame = session.hasFirstFrame,
                                sessionId = session.sessionId,
                                onRequestKeyframeRetry = {
                                    if (session.state == CastState.CASTING_QSD ||
                                        session.state == CastState.RECONNECT_GRACE
                                    ) {
                                        svc.coreBridge.requestKeyframe()
                                    } else if (session.state == CastState.CASTING_AP_MIRROR) {
                                        svc.videoDecoder.requestAirPlayMirrorRecovery()
                                    }
                                    osdToast = "已请求关键帧重试"
                                },
                                onReturnToStandby = { svc.coordinator.forceDisconnect() },
                                onSurfaceAvailable = { surface ->
                                    svc.videoDecoder.configureAndStart(
                                        surface = surface,
                                        mimeType = negotiatedMime,
                                        width = streamWidth,
                                        height = streamHeight,
                                        onSurfaceReady = {
                                            if (session.state == CastState.CASTING_QSD ||
                                                session.state == CastState.RECONNECT_GRACE
                                            ) {
                                                svc.coreBridge.requestKeyframe()
                                            }
                                        },
                                    )
                                },
                                onSurfaceDestroyed = { svc.videoDecoder.release(clearCsd = false) },
                                diagnosticsHudVisible = cfg.system.showDiagnosticsHud,
                            )
                        }

                        CastState.CASTING_AP_VIDEO -> {
                            val mergedVideoCommands = remember(svc) {
                                merge(
                                    svc.uxPlayBridge.hlsCommands,
                                    svc.dlnaServer.remoteCommands.map { cmd ->
                                        when (cmd) {
                                            is DlnaRemoteCommand.Scrub -> HlsRemoteCommand.Scrub(
                                                positionMs = cmd.positionMs,
                                                sessionId = cmd.sessionId,
                                                sourceMode = "dlna_video",
                                            )
                                            is DlnaRemoteCommand.SetRate -> HlsRemoteCommand.SetRate(
                                                rate = cmd.rate,
                                                sessionId = cmd.sessionId,
                                                sourceMode = "dlna_video",
                                            )
                                            is DlnaRemoteCommand.SetVolume -> HlsRemoteCommand.SetVolume(
                                                volumePercent = cmd.volumePercent,
                                                sessionId = cmd.sessionId,
                                                sourceMode = "dlna_video",
                                            )
                                            is DlnaRemoteCommand.SetMuted -> HlsRemoteCommand.SetMuted(
                                                muted = cmd.muted,
                                                sessionId = cmd.sessionId,
                                                sourceMode = "dlna_video",
                                            )
                                            is DlnaRemoteCommand.Stop -> HlsRemoteCommand.Stop(
                                                sessionId = cmd.sessionId,
                                                sourceMode = "dlna_video",
                                            )
                                        }
                                    },
                                )
                            }
                            val boundSessionId = session.sessionId.orEmpty()
                            val boundMediaGen = session.mediaGeneration
                            val boundMode = session.activeMode.orEmpty()
                            key(boundSessionId, boundMediaGen, session.activeMediaUrl) {
                                AirPlayVideoPlayerScreen(
                                    loadingScalePct = cfg.display.loadingScalePct,
                                    displayWidth = activeDisplaySpec.first,
                                    displayHeight = activeDisplaySpec.second,
                                    mediaUrl = session.activeMediaUrl.orEmpty(),
                                    activeSessionId = boundSessionId,
                                    activeMode = boundMode,
                                    startPositionMs = (session.activeMediaStartPositionSec * 1_000.0).toLong().coerceAtLeast(0L),
                                    remoteCommands = mergedVideoCommands,
                                    consumeInitialTransport = { sid ->
                                        if (boundMode == "airplay_video") {
                                            svc.uxPlayBridge.consumePendingHlsTransportState(sid)
                                        } else {
                                            null
                                        }
                                    },
                                    onFirstFrameRendered = {
                                        svc.coordinator.markFirstFrameRendered(true, boundMediaGen)
                                    },
                                    onPlaybackStateReport = { report ->
                                        if (boundMode == "dlna_video") {
                                            svc.dlnaServer.reportPlaybackState(
                                                report.isPlaying,
                                                report.positionMs,
                                                report.durationMs,
                                            )
                                        } else {
                                            svc.uxPlayBridge.reportHlsPlayback(
                                                playWhenReady = report.playWhenReady,
                                                isPlaying = report.isPlaying,
                                                isReady = report.isReady,
                                                isBuffering = report.isBuffering,
                                                speed = report.speed,
                                                positionMs = report.positionMs,
                                                durationMs = report.durationMs,
                                            )
                                        }
                                    },
                                    onDiagnosticsReport = { diag ->
                                        latestExoDiagnostics = diag
                                    },
                                    onExit = { reason, errorToast ->
                                        if (!errorToast.isNullOrBlank()) {
                                            osdToast = errorToast
                                        }
                                        if (boundSessionId.isNotBlank()) {
                                            val ended = svc.coordinator.endSession(
                                                sessionId = boundSessionId,
                                                reason = reason,
                                                expectedMediaGeneration = boundMediaGen,
                                            )
                                            if (ended) {
                                                if (boundMode == "dlna_video") {
                                                    svc.dlnaServer.onSessionStoppedExternally()
                                                } else {
                                                    svc.uxPlayBridge.disconnectCurrent(reason)
                                                }
                                            }
                                        }
                                    },
                                )
                            }
                        }

                        CastState.IDLE, CastState.PIN_CHALLENGE, CastState.CASTING_AP_AUDIO -> {
                            StandbyDisplay(this@MainActivity, uiState, { glWallpaper = it }, { uhdStandby = it },
                                { wallpaperHdrOutput = it }) { uhd ->
                                StandbyScreen(
                                    uiState = uiState,
                                    mediaDir = mediaDir,
                                    wallpaperDir = wallpaperDir,
                                    uhd = uhd,
                                    onWallpaperDecoded = { decodedWallpaper = it },
                                    onActiveWallpaperChanged = { activeWallpaperFile = it },
                                )
                            }
                        }
                    }

                    DiagnosticsHudOverlay(
                        snapshot = diagnosticsSnapshot,
                        session = session,
                        visible = cfg.system.showDiagnosticsHud,
                        modifier = Modifier.align(Alignment.TopStart),
                    )

                    TransientOsdToast(
                        message = uiState.osdToastMessage,
                        modifier = Modifier.align(Alignment.TopEnd),
                    )

                    RemoteAdminDrawer(
                        uiState = uiState,
                        onDismiss = {
                            drawerOpenState.value = false
                            tempQr = false
                        },
                        onToggleTempQr = { tempQr = !tempQr },
                        onForceDisconnect = {
                            svc.coordinator.forceDisconnect()
                            drawerOpenState.value = false
                            tempQr = false
                        },
                        onResetAdminPassword = {
                            val updated = svc.configRepository.update {
                                it.copy(security = it.security.copy(adminPasswordHash = null))
                            }
                            svc.coordinator.onConfigUpdated(updated)
                            svc.onAdminPasswordResetFromRemote()
                            osdToast = "管理员密码已重置，所有手机会话已注销"
                        },
                        onRevokeAllPairingSessions = {
                            svc.pairingRegistry.revokeAll()
                            osdToast = "已撤销全部网页管理授权"
                        },
                        onToggleAutoStart = { enabled ->
                            svc.configRepository.update {
                                it.copy(system = it.system.copy(autoStartOnBoot = enabled))
                            }
                        },
                        onToggleKeepScreenOn = { enabled ->
                            svc.configRepository.update {
                                it.copy(system = it.system.copy(keepScreenOn = enabled))
                            }
                        },
                        onToggleOledShift = { enabled ->
                            svc.configRepository.update {
                                it.copy(system = it.system.copy(oledPixelShift = enabled))
                            }
                        },
                        onToggleDiagnosticsEnabled = { enabled ->
                            val updated = svc.configRepository.update {
                                it.copy(security = it.security.copy(diagnosticsEnabled = enabled))
                            }
                            svc.coordinator.onConfigUpdated(updated)
                        },
                        onToggleDiagnosticsHud = { enabled ->
                            svc.configRepository.update {
                                it.copy(system = it.system.copy(showDiagnosticsHud = enabled))
                            }
                            osdToast = if (enabled) "已开启左上角性能调试浮层" else "已关闭左上角性能调试浮层"
                        },
                        onToggleWallpaperUhd = { enabled ->
                            svc.configRepository.update {
                                it.copy(wallpapers = it.wallpapers.copy(uhdDecode = enabled))
                            }
                            osdToast = if (enabled) "待机画面将根据设备能力使用 4K" else "已关闭待机 4K 解码与渲染"
                        },
                        onToggleWallpaperHdr = { enabled ->
                            svc.configRepository.update {
                                it.copy(wallpapers = it.wallpapers.copy(hdrEnabled = enabled))
                            }
                            osdToast = if (enabled) "HDR 壁纸将按设备能力自动适配" else "壁纸将使用 SDR 显示"
                        },
                        onToggleWallpaperMotion = { enabled ->
                            svc.configRepository.update {
                                it.copy(wallpapers = it.wallpapers.copy(dynamicMotion = enabled))
                            }
                            osdToast = if (enabled) "已开启背景图片灵动动效" else "已关闭背景图片灵动动效"
                        },
                        updates = updates,
                        onCheckUpdate = { scope.launch { updates.check(true) { osdToast = it } } },
                        onInstallUpdate = { scope.launch { updates.install { osdToast = it } } },
                        overlayPermissionMissing = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                            !canDrawOverlaysState.value,
                        onOpenOverlayPermissionGuide = {
                            showOverlayPermissionGuideState.value = true
                        },
                        modifier = Modifier.align(Alignment.CenterEnd),
                    )

                    AutoStartOverlayPermissionOverlay(
                        visible = showOverlayPermissionGuideState.value,
                        onOpenSettings = {
                            showOverlayPermissionGuideState.value = false
                            if (!launchOverlayPermissionSettings()) {
                                osdToast = "当前电视系统不支持跳转悬浮窗设置，请在系统设置中手动授予悬浮窗权限"
                            }
                        },
                        onLater = {
                            showOverlayPermissionGuideState.value = false
                            osdToast = "未授予悬浮窗权限，收到投屏或开机时可能无法自动显示"
                        },
                    )

                    pendingPairingRequests.firstOrNull()?.let { req ->
                        key(req.requestId) {
                            ManagedPairingApprovalOverlay(
                                verificationCode = req.verificationCode,
                                expiresAtMs = req.expiresAtMs,
                                onApprove = {
                                    svc.pairingRegistry.approveRequest(req.requestId)
                                    osdToast = "已批准网页管理授权（30 分钟）"
                                },
                                onReject = {
                                    svc.pairingRegistry.rejectRequest(req.requestId)
                                    osdToast = "已拒绝网页管理授权请求"
                                },
                            )
                        }
                    }
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val granted = isOverlayPermissionGranted()
        canDrawOverlaysState.value = granted
        if (awaitingOverlayPermissionReturn) {
            awaitingOverlayPermissionReturn = false
            showOverlayPermissionGuideState.value = false
            pendingOverlayToastState.value = if (granted) {
                "已开启悬浮窗权限，收到投屏时可自动打开 QuickScreen"
            } else {
                "仍未授予悬浮窗权限，收到投屏或开机时可能无法自动显示"
            }
        }
        applyPreferredHdmiDisplayMode()
        ActiveRuntime.service?.refreshDisplayResolution()
    }

    override fun onStart() {
        super.onStart()
        ActiveRuntime.setReceiverVisible(true)
    }

    override fun onStop() {
        // A transient system dialog only pauses us. Home / another app actually hides the surface.
        if (!isChangingConfigurations) ActiveRuntime.setReceiverVisible(false)
        super.onStop()
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        val svc = ActiveRuntime.service
        val state = svc?.coordinator?.state?.value?.state
        val pendingPairing = svc?.pairingRegistry?.pendingRequests?.value?.firstOrNull()

        // BACK rejects an active Managed Pairing modal cleanly before closing drawer or Activity
        if (keyCode == KeyEvent.KEYCODE_BACK && pendingPairing != null) {
            svc.pairingRegistry.rejectRequest(pendingPairing.requestId)
            return true
        }

        // BACK dismisses the auto-start overlay permission modal cleanly
        if (keyCode == KeyEvent.KEYCODE_BACK && showOverlayPermissionGuideState.value) {
            showOverlayPermissionGuideState.value = false
            pendingOverlayToastState.value = "未授予悬浮窗权限，收到投屏或开机时可能无法自动显示"
            return true
        }

        // KEYCODE_MENU always toggles the remote operations drawer, even during active video casting (S6)
        if (keyCode == KeyEvent.KEYCODE_MENU) {
            drawerOpenState.value = !drawerOpenState.value
            return true
        }

        // BACK closes the drawer first before propagating to AirPlay player or Activity
        if (keyCode == KeyEvent.KEYCODE_BACK && drawerOpenState.value) {
            drawerOpenState.value = false
            return true
        }

        // OK / DPAD_CENTER opens the drawer when idle or playing background RAOP audio
        if (
            pendingPairing == null &&
            !showOverlayPermissionGuideState.value &&
            (state == CastState.IDLE || state == CastState.CASTING_AP_AUDIO)
        ) {
            if (keyCode == KeyEvent.KEYCODE_DPAD_CENTER || keyCode == KeyEvent.KEYCODE_ENTER) {
                drawerOpenState.value = !drawerOpenState.value
                return true
            }
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            applyImmersiveFullscreen()
        }
    }

    private fun detectActiveDisplaySpec(fallbackService: QuickScreenForegroundService?): Triple<Int, Int, Int> {
        val disp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }
        val mode = runCatching { disp?.mode }.getOrNull()
        if (mode != null && mode.physicalWidth > 0 && mode.physicalHeight > 0) {
            val w = maxOf(mode.physicalWidth, mode.physicalHeight)
            val h = minOf(mode.physicalWidth, mode.physicalHeight)
            val hz = mode.refreshRate.roundToInt().coerceIn(24, 120)
            return Triple(w, h, hz)
        }
        return fallbackService?.currentDisplaySpec() ?: Triple(1920, 1080, 60)
    }

    private fun applyPreferredHdmiDisplayMode() {
        if (ActiveRuntime.service?.coordinator?.state?.value?.isBusy == true) {
            return
        }
        val disp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }
        val candidates = disp?.supportedModes.orEmpty().map {
            DisplayModeCandidate(it.modeId, it.physicalWidth, it.physicalHeight, it.refreshRate)
        }
        val best = selectBestHdmiDisplayMode(candidates) ?: return
        if (window.attributes.preferredDisplayModeId != best.modeId) {
            window.attributes = window.attributes.apply {
                preferredDisplayModeId = best.modeId
            }
            Log.i(
                "QuickScreenDisplay",
                "Requested preferred HDMI modeId=${best.modeId} (${best.width}x${best.height}@${best.refreshRate}Hz)",
            )
        }
        displayModeRefreshTick.longValue += 1L
    }

    private fun applyImmersiveFullscreen() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        WindowInsetsControllerCompat(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    private fun isOverlayPermissionGranted(): Boolean =
        runCatching { Settings.canDrawOverlays(this) }.getOrDefault(false)

    private fun launchOverlayPermissionSettings(): Boolean {
        val packageUri = Uri.parse("package:$packageName")
        val candidates = listOf(
            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, packageUri),
            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri),
        )
        for (intent in candidates) {
            val launched = runCatching {
                startActivity(intent)
                true
            }.getOrDefault(false)
            if (launched) {
                awaitingOverlayPermissionReturn = true
                return true
            }
        }
        return false
    }

    private fun startReceiverService() {
        val intent = Intent(this, QuickScreenForegroundService::class.java)
        ContextCompat.startForegroundService(this, intent)
    }

    companion object {
        private const val BOOT_PREFS_NAME = "quickscreen_boot_prefs"
        private const val KEY_OVERLAY_PROMPTED_FOR_AUTOSTART = "overlay_prompted_for_autostart"
    }
}
