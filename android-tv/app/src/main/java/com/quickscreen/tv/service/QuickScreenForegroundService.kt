package com.quickscreen.tv.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.DisplayMetrics
import android.util.Log
import android.view.WindowManager
import com.quickscreen.tv.BuildConfig
import com.quickscreen.tv.MainActivity
import com.quickscreen.tv.airplay.QuickScreenCoreBridge
import com.quickscreen.tv.airplay.UxPlayBridge
import com.quickscreen.tv.backup.ApkUpdateValidator
import com.quickscreen.tv.config.DEFAULT_CONTROL_PORT
import com.quickscreen.tv.config.QuickScreenConfigRepository
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.EngineEventSink
import com.quickscreen.tv.coordinator.MdnsAdvertiser
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import com.quickscreen.tv.security.ManagedPairingRegistry
import com.quickscreen.tv.update.ApkInstaller
import com.quickscreen.tv.web.WebAdminServer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.security.MessageDigest

class QuickScreenForegroundService : Service() {

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var nsdManager: NsdManager? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var lastMdnsBroadcastName: String = ""
    private var lastMdnsTxtRecords: Map<String, String> = emptyMap()

    lateinit var configRepository: QuickScreenConfigRepository
        private set
    lateinit var coordinator: CastSessionCoordinator
        private set
    lateinit var webServer: WebAdminServer
        private set
    lateinit var videoDecoder: LowLatencySurfaceDecoder
        private set
    lateinit var audioSink: LowLatencyAudioSink
        private set
    lateinit var uxPlayBridge: UxPlayBridge
        private set
    lateinit var coreBridge: QuickScreenCoreBridge
        private set
    lateinit var pairingRegistry: ManagedPairingRegistry
        private set

    val boundDirectPort: Int
        get() = if (::coreBridge.isInitialized && coreBridge.isListening) {
            coreBridge.boundTcpPort
        } else {
            configRepository.current.system.controlPort
        }

    override fun onCreate() {
        super.onCreate()
        startAsForeground()

        val filesPath = filesDir.toPath()
        val mediaDir = filesPath.resolve("media")
        val updatesDir = filesPath.resolve("updates")
        configRepository = QuickScreenConfigRepository(filesPath.resolve("config.json")).also {
            it.loadOrCreate()
        }

        pairingRegistry = ManagedPairingRegistry()
        videoDecoder = LowLatencySurfaceDecoder(
            onFirstFrameRendered = { rendered ->
                if (::coordinator.isInitialized) {
                    coordinator.markFirstFrameRendered(rendered)
                }
            },
        )
        audioSink = LowLatencyAudioSink(videoPtsMsProvider = { videoDecoder.lastRenderedVideoPtsMs })
        nsdManager = getSystemService(Context.NSD_SERVICE) as? NsdManager

        coordinator = CastSessionCoordinator(
            initialConfig = configRepository.current,
            scope = serviceScope,
            appVersion = BuildConfig.VERSION_NAME,
            engineSink = object : EngineEventSink {
                override fun onPreemptQsd(sessionId: String, byClientName: String) {
                    if (::coreBridge.isInitialized) {
                        coreBridge.preemptActive(byClientName)
                    }
                    videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
                    audioSink.stop()
                }

                override fun onExternalBusyChanged(activeAirPlayCaster: String?) {
                    if (::coreBridge.isInitialized && coreBridge.isListening) {
                        coreBridge.setExternalBusy(activeAirPlayCaster)
                    }
                }

                override fun onStopAirPlayMirror(reason: String) {
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.disconnectCurrent(reason)
                    }
                }

                override fun onStopAirPlayVideo(reason: String) {
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.disconnectCurrent(reason)
                    }
                }

                override fun onStopAirPlayAudio(reason: String) {
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.disconnectCurrent(reason)
                    }
                }

                override fun onSessionEnded(sessionId: String, reason: String) {
                    if (reason == "force_disconnect" && ::coreBridge.isInitialized) {
                        coreBridge.forceDisconnect()
                    }
                    videoDecoder.stopDecodingPreservingSurface(clearCsd = true)
                    audioSink.stop()
                }

                override fun onPolicyChanged(requiredPin: String?, preemptionPolicy: String) {
                    if (::coreBridge.isInitialized && coreBridge.isListening) {
                        val policyCode = if (preemptionPolicy == "first_locked") 1 else 0
                        coreBridge.updatePolicy(requiredPin, policyCode)
                    }
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.updatePin(requiredPin)
                    }
                }
            },
            mdnsAdvertiser = object : MdnsAdvertiser {
                override fun publish(broadcastName: String, txtRecords: Map<String, String>) {
                    lastMdnsBroadcastName = broadcastName
                    lastMdnsTxtRecords = txtRecords
                    if (::coreBridge.isInitialized && coreBridge.isListening) {
                        reRegisterNsdService(broadcastName, txtRecords, coreBridge.boundTcpPort)
                    }
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.updateBroadcastName(broadcastName)
                    }
                }
            },
        )

        uxPlayBridge = UxPlayBridge(
            coordinator = coordinator,
            videoDecoder = videoDecoder,
            audioSink = audioSink,
            nsdManager = nsdManager,
            onHlsUrlRequested = { _, _ -> /* Observed reactively by MainActivity via coordinator.state */ },
            onAvailabilityChanged = { avail ->
                coordinator.updateEngineHealth { cur ->
                    cur.copy(
                        airplayLoaded = avail.nativeLoaded,
                        airplayListening = avail.listening,
                        airplayMdnsPublished = avail.mdnsPublished,
                    )
                }
            },
        )

        coreBridge = QuickScreenCoreBridge(
            coordinator = coordinator,
            videoDecoder = videoDecoder,
            audioSink = audioSink,
        )

        val cfg = configRepository.current
        val tlsDir = File(filesDir, "tls")
        val qsdStarted = coreBridge.startReceiverWithFallback(
            baseTcpPort = cfg.system.controlPort.takeIf { it > 0 } ?: DEFAULT_CONTROL_PORT,
            pinOrNull = coordinator.currentRequiredPin(),
            preemptionPolicy = if (cfg.security.preemptionPolicy == "first_locked") 1 else 0,
            tlsCertFile = File(tlsDir, "receiver.crt"),
            tlsKeyFile = File(tlsDir, "receiver.key"),
        )
        coordinator.updateEngineHealth { cur ->
            cur.copy(
                qsdLoaded = coreBridge.nativeLoaded,
                qsdListening = qsdStarted,
                qsdPort = if (qsdStarted) coreBridge.boundTcpPort else 0,
            )
        }
        if (qsdStarted) {
            reRegisterNsdService(
                broadcastName = lastMdnsBroadcastName.ifBlank { cfg.resolvedBroadcastName() },
                txtRecords = lastMdnsTxtRecords,
                boundPort = coreBridge.boundTcpPort,
            )
        } else {
            Log.e(TAG, "QuickScreen Direct failed to bind any port near ${cfg.system.controlPort}")
        }

        // Sync initial PIN into AirPlay engine before starting so DNS-SD advertises accurate pw flag (E3)
        uxPlayBridge.updatePin(coordinator.currentRequiredPin())
        val airplayStarted = uxPlayBridge.start(cfg.resolvedBroadcastName(), cfg.deviceId)
        if (!airplayStarted) {
            Log.w(TAG, "UxPlay AirPlay engine failed to start")
        }
        val selfTestOk = uxPlayBridge.selfTestCallbacks()
        if (selfTestOk) {
            Log.i(TAG, "UxPlayBridge.nativeSelfTestCallbacks() PASSED")
        } else {
            Log.e(TAG, "UxPlayBridge.nativeSelfTestCallbacks() FAILED")
        }

        val installer = ApkInstaller(applicationContext)
        val (displayW, displayH) = detectTvDisplayResolution()
        val (installedVersionCode, installedCertSha256) = extractInstalledApkSigningInfo()
        val apkUpdateValidator = ApkUpdateValidator(
            expectedPackageName = packageName,
            installedVersionCode = installedVersionCode,
            expectedSignerCertSha256 = installedCertSha256.takeIf { it.isNotEmpty() },
        )
        Log.i(
            TAG,
            "Configured ApkUpdateValidator: pkg=$packageName versionCode=$installedVersionCode signers=${installedCertSha256.size}",
        )
        webServer = startWebServerWithFallback(
            mediaDir = mediaDir,
            updatesDir = updatesDir,
            apkInstaller = installer,
            apkUpdateValidator = apkUpdateValidator,
            maxWallpaperWidth = displayW,
            maxWallpaperHeight = displayH,
        )

        observeForegroundActivation()
        ActiveRuntime.attach(this)
    }

    private fun observeForegroundActivation() {
        serviceScope.launch {
            var lastActivatedSessionId: String? = null
            coordinator.state.collect { snap ->
                val isActiveCast = snap.state == CastState.CASTING_QSD ||
                    snap.state == CastState.CASTING_AP_MIRROR ||
                    snap.state == CastState.CASTING_AP_VIDEO
                if (isActiveCast && !snap.appInForeground && snap.sessionId != lastActivatedSessionId) {
                    lastActivatedSessionId = snap.sessionId
                    bringMainActivityToForeground("cast_session_started")
                } else if (!isActiveCast) {
                    lastActivatedSessionId = null
                }
            }
        }
        serviceScope.launch {
            var lastPendingId: String? = null
            pairingRegistry.pendingRequests.collect { list ->
                val head = list.firstOrNull()
                if (head != null && head.requestId != lastPendingId && !coordinator.state.value.appInForeground) {
                    lastPendingId = head.requestId
                    bringMainActivityToForeground("managed_pairing_request")
                } else if (head == null) {
                    lastPendingId = null
                }
            }
        }
    }

    private fun bringMainActivityToForeground(reason: String) {
        runCatching {
            val intent = Intent(this, MainActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
                )
            }
            startActivity(intent)
            Log.i(TAG, "Brought MainActivity to foreground (reason=$reason)")
        }.onFailure { e ->
            Log.w(TAG, "Failed to bring MainActivity to foreground ($reason): ${e.message}")
        }
    }

    private fun extractInstalledApkSigningInfo(): Pair<Long, Set<String>> {
        val versionCode = BuildConfig.VERSION_CODE.toLong()
        val fingerprints = runCatching {
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                @Suppress("DEPRECATION")
                PackageManager.GET_SIGNATURES
            }
            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(flags.toLong()))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(packageName, flags)
            }
            val rawSigners = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val signingInfo = pkgInfo.signingInfo
                when {
                    signingInfo == null -> emptyArray()
                    signingInfo.hasMultipleSigners() -> signingInfo.apkContentsSigners
                    else -> signingInfo.signingCertificateHistory
                }
            } else {
                @Suppress("DEPRECATION")
                pkgInfo.signatures ?: emptyArray()
            }
            val md = MessageDigest.getInstance("SHA-256")
            rawSigners.mapNotNull { sig ->
                val bytes = sig?.toByteArray() ?: return@mapNotNull null
                md.reset()
                md.digest(bytes).joinToString("") { b -> "%02x".format(b) }
            }.toSet()
        }.getOrElse { e ->
            Log.w(TAG, "Unable to read installed APK signing certificates: ${e.message}")
            emptySet()
        }
        return versionCode to fingerprints
    }

    fun onAdminPasswordResetFromRemote() {
        webServer.revokeAllAuthSessions("Admin password reset from TV remote")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_STICKY

    override fun onDestroy() {
        ActiveRuntime.detach(this)
        unregisterNsdLocked()
        runCatching { webServer.stop() }
        runCatching { uxPlayBridge.stop() }
        runCatching { coreBridge.stopReceiver() }
        videoDecoder.release(clearCsd = true)
        audioSink.stop()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun detectTvDisplayResolution(): Pair<Int, Int> {
        val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        val (w, h) = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wm != null) {
            val bounds = wm.maximumWindowMetrics.bounds
            bounds.width() to bounds.height()
        } else {
            val dm: DisplayMetrics = resources.displayMetrics
            dm.widthPixels to dm.heightPixels
        }
        val longEdge = maxOf(w, h).coerceIn(1280, 3840)
        val shortEdge = minOf(w, h).coerceIn(720, 2160)
        return longEdge to shortEdge
    }

    private fun startWebServerWithFallback(
        mediaDir: java.nio.file.Path,
        updatesDir: java.nio.file.Path,
        apkInstaller: ApkInstaller,
        apkUpdateValidator: ApkUpdateValidator,
        maxWallpaperWidth: Int,
        maxWallpaperHeight: Int,
    ): WebAdminServer {
        val basePort = configRepository.current.system.webPort
        val assetLoader: (String) -> ByteArray? = { name ->
            runCatching { assets.open("web-admin/$name").use { it.readBytes() } }.getOrNull()
        }
        var lastError: Throwable? = null
        for (offset in 0..10) {
            val candidatePort = basePort + offset
            val srv = WebAdminServer(
                configRepository = configRepository,
                coordinator = coordinator,
                mediaDir = mediaDir,
                updatesDir = updatesDir,
                lanIpProvider = ::detectLanIpv4,
                appVersion = BuildConfig.VERSION_NAME,
                maxWallpaperWidth = maxWallpaperWidth,
                maxWallpaperHeight = maxWallpaperHeight,
                apkUpdateValidator = apkUpdateValidator,
                pairingRegistry = pairingRegistry,
                maxWallpaperWidthProvider = { detectTvDisplayResolution().first },
                maxWallpaperHeightProvider = { detectTvDisplayResolution().second },
                controlPortProvider = { boundDirectPort },
                apkInstallTrigger = { apkPath -> apkInstaller.launchSystemInstaller(apkPath) },
                staticAssetsProvider = assetLoader,
                host = "0.0.0.0",
                port = candidatePort,
            )
            try {
                srv.start()
                return srv
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "Port $candidatePort unavailable, trying next: ${e.message}")
            }
        }
        throw IllegalStateException("Failed to bind WebAdminServer", lastError)
    }

    private fun reRegisterNsdService(
        broadcastName: String,
        txtRecords: Map<String, String>,
        boundPort: Int,
    ) {
        val mgr = nsdManager ?: return
        if (boundPort <= 0) return
        unregisterNsdLocked()
        val info = NsdServiceInfo().apply {
            serviceName = broadcastName
            serviceType = "_quickscreen._tcp."
            port = boundPort
            for ((k, v) in txtRecords) {
                setAttribute(k, v)
            }
            coreBridge.certSha256?.takeIf { it.isNotBlank() }?.let { setAttribute("cert", it) }
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                Log.i(TAG, "Direct mDNS registered: '${serviceInfo.serviceName}':$boundPort")
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "Direct mDNS register failed: $errorCode")
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }
        registrationListener = listener
        runCatching { mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
    }

    private fun unregisterNsdLocked() {
        val listener = registrationListener ?: return
        registrationListener = null
        runCatching { nsdManager?.unregisterService(listener) }
    }

    private fun startAsForeground() {
        val channelId = "quickscreen_service"
        val mgr = getSystemService(NotificationManager::class.java)
        mgr.createNotificationChannel(
            NotificationChannel(channelId, "QuickScreen Receiver", NotificationManager.IMPORTANCE_LOW),
        )
        val notification = Notification.Builder(this, channelId)
            .setContentTitle("QuickScreen 投屏服务运行中")
            .setContentText("等待 AirPlay 或 QuickScreen 桌面端连接")
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .build()
        startForeground(1001, notification)
    }

    companion object {
        private const val TAG = "QuickScreenService"

        fun detectLanIpv4(): String {
            val interfaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }.getOrNull().orEmpty()
            val candidates = mutableListOf<Pair<Int, String>>()
            for (iface in interfaces) {
                if (!iface.isUp || iface.isLoopback) continue
                val priority = if (iface.name.startsWith("eth")) 0 else 1
                for (addr in iface.inetAddresses.toList()) {
                    if (addr is Inet4Address && !addr.isLoopbackAddress && addr.isSiteLocalAddress) {
                        candidates += priority to (addr.hostAddress ?: continue)
                    }
                }
            }
            return candidates.sortedBy { it.first }.firstOrNull()?.second ?: ""
        }
    }
}

object ActiveRuntime {
    @Volatile
    var service: QuickScreenForegroundService? = null
        private set

    fun attach(svc: QuickScreenForegroundService) {
        service = svc
    }

    fun detach(svc: QuickScreenForegroundService) {
        if (service === svc) service = null
    }
}
