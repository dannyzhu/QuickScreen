package com.quickscreen.tv

import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkRequest
import android.os.Bundle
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
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import com.quickscreen.tv.airplay.AirPlayVideoPlayerScreen
import com.quickscreen.tv.config.QuickConnectCode
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.service.ActiveRuntime
import com.quickscreen.tv.service.QuickScreenForegroundService
import com.quickscreen.tv.ui.CastVideoSurfaceScreen
import com.quickscreen.tv.ui.ManagedPairingApprovalOverlay
import com.quickscreen.tv.ui.QuickScreenUiState
import com.quickscreen.tv.ui.RemoteAdminDrawer
import com.quickscreen.tv.ui.StandbyScreen
import com.quickscreen.tv.ui.TransientOsdToast
import com.quickscreen.tv.ui.computeLissajousShift
import com.quickscreen.tv.ui.computeRightRegionLuminance
import com.quickscreen.tv.web.GitHubReleaseUpdateChecker
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : ComponentActivity() {

    private val drawerOpenState = mutableStateOf(false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        startReceiverService()
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        applyImmersiveFullscreen()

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
                    if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                        svc.coordinator.updateAppForeground(true)
                    }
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
                var shiftTick by remember { mutableLongStateOf(0L) }
                var lanIp by remember { mutableStateOf(QuickScreenForegroundService.detectLanIpv4()) }
                var activeWallpaperFile by remember { mutableStateOf<String?>(cfg.wallpapers.items.firstOrNull()?.file) }
                var sampledLuminance by remember { mutableStateOf(0.2f) }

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

                // Re-sample wallpaper right-region luminance whenever the active slideshow image changes
                LaunchedEffect(activeWallpaperFile, cfg.display.cardTheme) {
                    if (cfg.display.cardTheme == "auto") {
                        val file = activeWallpaperFile
                            ?.takeUnless { it.startsWith("builtin://") }
                            ?.let { File(File(filesDir, "media"), it.removePrefix("media/")) }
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

                // Update keep-screen-on window flag dynamically
                LaunchedEffect(cfg.system.keepScreenOn) {
                    if (cfg.system.keepScreenOn) {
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

                // Instant (<1s) LAN reactivity via ConnectivityManager.NetworkCallback
                DisposableEffect(Unit) {
                    val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                    val callback = object : ConnectivityManager.NetworkCallback() {
                        private fun refreshIp() {
                            val nextIp = QuickScreenForegroundService.detectLanIpv4()
                            runOnUiThread { lanIp = nextIp }
                        }

                        override fun onAvailable(network: Network) = refreshIp()
                        override fun onLost(network: Network) = refreshIp()
                        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) = refreshIp()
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

                // 5-second fallback poll in case an interface IP changes silently
                LaunchedEffect(Unit) {
                    while (true) {
                        lanIp = QuickScreenForegroundService.detectLanIpv4()
                        delay(5_000L)
                    }
                }

                // 2.5-second transient OSD toast on cast session transitions
                LaunchedEffect(session.state, session.activeCaster, session.activeMode) {
                    val modeLabel = when (session.activeMode) {
                        "extend" -> "扩展副屏"
                        "app_window" -> "应用窗口共享"
                        else -> "镜像屏幕"
                    }
                    val msg = when (session.state) {
                        CastState.CASTING_QSD -> "已连接 · ${session.activeCaster ?: "设备"} ($modeLabel)"
                        CastState.CASTING_AP_MIRROR -> "AirPlay 镜像 · ${session.activeCaster ?: "Apple 设备"}"
                        CastState.CASTING_AP_VIDEO -> "AirPlay 视频直投 · ${session.activeCaster ?: "Apple 设备"}"
                        else -> null
                    }
                    if (msg != null) {
                        osdToast = msg
                    }
                }

                val boundDirectPort = svc.boundDirectPort
                val uiState = QuickScreenUiState(
                    config = cfg,
                    preview = preview,
                    session = session,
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
                    pendingPairingRequests = pendingPairingRequests,
                    approvedPairingSessions = approvedPairingSessions,
                )

                val negotiatedMime = when {
                    session.videoCodec.equals("h264", ignoreCase = true) ||
                        session.videoCodec.equals("avc", ignoreCase = true) -> MediaFormat.MIMETYPE_VIDEO_AVC
                    session.videoCodec.equals("h265", ignoreCase = true) ||
                        session.videoCodec.equals("hevc", ignoreCase = true) -> MediaFormat.MIMETYPE_VIDEO_HEVC
                    session.state == CastState.CASTING_QSD -> MediaFormat.MIMETYPE_VIDEO_HEVC
                    else -> MediaFormat.MIMETYPE_VIDEO_AVC
                }
                val streamWidth = session.videoWidth.takeIf { it > 0 } ?: decoderVideoSize.first
                val streamHeight = session.videoHeight.takeIf { it > 0 } ?: decoderVideoSize.second

                // Dynamically reconfigure decoder if negotiated codec or resolution changes mid-session
                LaunchedEffect(session.state, negotiatedMime, streamWidth, streamHeight) {
                    if (session.state == CastState.CASTING_QSD || session.state == CastState.CASTING_AP_MIRROR) {
                        svc.videoDecoder.updateStreamFormat(negotiatedMime, streamWidth, streamHeight)
                    }
                }

                Box(modifier = Modifier.fillMaxSize()) {
                    when (session.state) {
                        CastState.CASTING_QSD, CastState.CASTING_AP_MIRROR, CastState.RECONNECT_GRACE -> {
                            CastVideoSurfaceScreen(
                                videoWidth = decoderVideoSize.first.takeIf { it > 0 } ?: streamWidth,
                                videoHeight = decoderVideoSize.second.takeIf { it > 0 } ?: streamHeight,
                                isGracePeriod = session.state == CastState.RECONNECT_GRACE,
                                graceRemainingSec = session.graceRemainingSec,
                                hasFirstFrame = session.hasFirstFrame,
                                activeCaster = session.activeCaster,
                                onRequestKeyframeRetry = {
                                    if (session.state == CastState.CASTING_QSD ||
                                        session.state == CastState.RECONNECT_GRACE
                                    ) {
                                        svc.coreBridge.requestKeyframe()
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
                            )
                        }

                        CastState.CASTING_AP_VIDEO -> {
                            AirPlayVideoPlayerScreen(
                                mediaUrl = session.activeMediaUrl.orEmpty(),
                                startPositionMs = (session.activeMediaStartPositionSec * 1_000.0).toLong().coerceAtLeast(0L),
                                remoteCommands = svc.uxPlayBridge.hlsCommands,
                                onPlaybackStateReport = { playing, posMs, durMs ->
                                    svc.uxPlayBridge.reportHlsPlayback(playing, posMs, durMs)
                                },
                                onExit = { svc.coordinator.forceDisconnect() },
                            )
                        }

                        CastState.IDLE, CastState.PIN_CHALLENGE, CastState.CASTING_AP_AUDIO -> {
                            StandbyScreen(
                                uiState = uiState,
                                mediaDir = File(filesDir, "media"),
                                onActiveWallpaperChanged = { activeWallpaperFile = it },
                            )
                        }
                    }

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
                        onCheckUpdate = {
                            osdToast = "正在检查 GitHub 新版本…"
                            scope.launch {
                                val res = withContext(Dispatchers.IO) {
                                    GitHubReleaseUpdateChecker(BuildConfig.VERSION_NAME).check()
                                }
                                osdToast = when {
                                    res.offline -> "无法连接 GitHub（请检查外网或通过手机端离线上传 APK 升级）"
                                    res.updateAvailable && !res.latestVersion.isNullOrBlank() ->
                                        "发现新版本 v${res.latestVersion}（当前 v${res.currentVersion}），请扫码上传更新"
                                    else -> "当前已是最新版本 (v${res.currentVersion})"
                                }
                            }
                        },
                        modifier = Modifier.align(Alignment.CenterEnd),
                    )

                    ManagedPairingApprovalOverlay(
                        request = pendingPairingRequests.firstOrNull(),
                        onApprove = { req ->
                            svc.pairingRegistry.approveRequest(req.requestId)
                            osdToast = "已批准「${req.clientLabel}」管理授权 (30分钟)"
                        },
                        onReject = { req ->
                            svc.pairingRegistry.rejectRequest(req.requestId)
                            osdToast = "已拒绝「${req.clientLabel}」的管理授权请求"
                        },
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        ActiveRuntime.service?.coordinator?.updateAppForeground(true)
    }

    override fun onPause() {
        ActiveRuntime.service?.coordinator?.updateAppForeground(false)
        super.onPause()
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
        if (pendingPairing == null && (state == CastState.IDLE || state == CastState.CASTING_AP_AUDIO)) {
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

    private fun applyImmersiveFullscreen() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        WindowInsetsControllerCompat(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    private fun startReceiverService() {
        val intent = Intent(this, QuickScreenForegroundService::class.java)
        startForegroundService(intent)
    }
}
