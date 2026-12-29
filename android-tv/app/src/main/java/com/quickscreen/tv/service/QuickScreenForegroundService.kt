package com.quickscreen.tv.service

import android.app.PendingIntent
import android.app.NotificationChannel
import android.provider.Settings
import android.widget.Toast
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.display.DisplayManager
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.WindowManager
import androidx.core.app.NotificationCompat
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
import com.quickscreen.tv.dlna.DlnaMediaRendererServer
import com.quickscreen.tv.media.DisplayModeCandidate
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import com.quickscreen.tv.media.selectBestHdmiDisplayMode
import com.quickscreen.tv.security.ManagedPairingRegistry
import com.quickscreen.tv.ui.TvNetworkConnectionInfo
import com.quickscreen.tv.ui.TvNetworkTransport
import com.quickscreen.tv.ui.sanitizeWifiSsid
import com.quickscreen.tv.update.ApkInstaller
import com.quickscreen.tv.web.WebAdminServer
import com.quickscreen.tv.web.DiscoveryStatus
import com.quickscreen.tv.config.DiscoveryMode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.launch
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.security.MessageDigest
import java.util.Locale
import kotlin.math.roundToInt

// Some Android 14 NSD implementations compare instance names across service types.
// Keep the configured name for AirPlay and give only Direct a distinct DNS label.
internal fun directMdnsInstanceName(broadcastName: String): String {
    val suffix = " (QuickScreen)"
    val input = CharBuffer.wrap(broadcastName)
    // Stop on a complete UTF-8 character within the 63-byte DNS label limit.
    val budget = ByteBuffer.allocate(63 - suffix.toByteArray().size)
    Charsets.UTF_8.newEncoder().encode(input, budget, true)
    val prefix = broadcastName.substring(0, input.position())
    val candidate = prefix + suffix
    // A full-length AirPlay name might already end with the same suffix.
    return if (broadcastName.startsWith(candidate, ignoreCase = true)) "$prefix (QS)" else candidate
}

internal data class HardwareVideoCodecCap(
    val codec: String,
    val maxWidth: Int,
    val maxHeight: Int,
    val maxFpsAt4K: Int,
    val maxFpsAt1080p: Int,
    val maxFpsAtDisplay: Int = 0,
    val supportedRate: ((Int, Int) -> Int)? = null,
)

internal fun resolveSingleCodecCapability(
    dispW: Int,
    dispH: Int,
    dispHz: Int,
    cap: HardwareVideoCodecCap,
): Triple<Int, Int, Int>? {
    if (cap.maxWidth <= 0 || cap.maxHeight <= 0) return null
    val capLong = maxOf(cap.maxWidth, cap.maxHeight)
    val capShort = minOf(cap.maxWidth, cap.maxHeight)
    if (cap.maxFpsAtDisplay >= 24 && dispW <= capLong && dispH <= capShort) {
        return Triple(dispW, dispH, minOf(dispHz, cap.maxFpsAtDisplay))
    }
    // Width and height maxima can describe mutually exclusive decoder modes.
    for ((long, short, rate) in listOf(Triple(3840,2160,cap.maxFpsAt4K), Triple(1920,1080,cap.maxFpsAt1080p))) {
        if (rate < 24 || long > capLong || short > capShort) continue
        val (w,h) = fitPanel(dispW, dispH, long, short)
        val verified = cap.supportedRate?.invoke(w,h) ?: rate
        if (verified >= 24) return Triple(w,h,minOf(dispHz, verified))
    }
    return null
}

internal fun resolvePerCodecCapabilities(
    displayWidth: Int,
    displayHeight: Int,
    displayRefreshHz: Int,
    decoderCaps: List<HardwareVideoCodecCap>,
): Map<String, Triple<Int, Int, Int>> {
    val dispW = maxOf(displayWidth, displayHeight).coerceIn(1280, 8192)
    val dispH = minOf(displayWidth, displayHeight).coerceIn(720, 4320)
    val dispHz = displayRefreshHz.coerceIn(24, 120)
    if (decoderCaps.isEmpty()) return emptyMap()

    val bestByCodec = LinkedHashMap<String, Triple<Int, Int, Int>>()
    for (cap in decoderCaps) {
        val codecKey = cap.codec.trim().lowercase(Locale.US)
        if (codecKey.isEmpty()) continue
        val resolved = resolveSingleCodecCapability(dispW, dispH, dispHz, cap) ?: continue
        val existing = bestByCodec[codecKey]
        if (existing == null || isBetterVideoCapability(resolved, existing)) {
            bestByCodec[codecKey] = resolved
        }
    }
    val ordered = LinkedHashMap<String, Triple<Int, Int, Int>>()
    for (preferred in listOf("h265", "h264")) {
        bestByCodec[preferred]?.let { ordered[preferred] = it }
    }
    for ((k, v) in bestByCodec) {
        if (k !in ordered) ordered[k] = v
    }
    return ordered
}

private fun isBetterVideoCapability(
    candidate: Triple<Int, Int, Int>,
    existing: Triple<Int, Int, Int>,
): Boolean {
    val candArea = candidate.first.toLong() * candidate.second.toLong()
    val existArea = existing.first.toLong() * existing.second.toLong()
    return candArea > existArea || (candArea == existArea && candidate.third > existing.third)
}

internal fun formatCodecCapabilities(perCodec: Map<String, Triple<Int, Int, Int>>): String =
    perCodec.entries.joinToString(",") { (codec, spec) ->
        "$codec:${spec.first}x${spec.second}@${spec.third}"
    }

internal fun resolveSupportedCodecOrder(
    perCodec: Map<String, Triple<Int, Int, Int>>,
): List<String> {
    if (perCodec.isEmpty()) return listOf("h264")
    val ordered = mutableListOf<String>()
    for (preferred in listOf("h265", "h264")) {
        if (perCodec.keys.any { it.trim().equals(preferred, ignoreCase = true) }) {
            ordered += preferred
        }
    }
    for (rawKey in perCodec.keys) {
        val normalized = rawKey.trim().lowercase(Locale.US)
        if (normalized.isNotEmpty() && normalized !in ordered) {
            ordered += normalized
        }
    }
    return if (ordered.isEmpty()) listOf("h264") else ordered
}

internal fun intersectDisplayAndDecoderCapabilities(
    displayWidth: Int,
    displayHeight: Int,
    displayRefreshHz: Int,
    decoderCaps: List<HardwareVideoCodecCap>,
): Triple<Int, Int, Int> {
    val dispW = maxOf(displayWidth, displayHeight).coerceIn(1280, 8192)
    val dispH = minOf(displayWidth, displayHeight).coerceIn(720, 4320)
    val dispHz = displayRefreshHz.coerceIn(24, 120)
    if (decoderCaps.isEmpty()) {
        return Triple(dispW, dispH, dispHz)
    }
    val perCodec = resolvePerCodecCapabilities(dispW, dispH, dispHz, decoderCaps)
    return perCodec["h265"] ?: perCodec["h264"] ?: perCodec.values.firstOrNull() ?: Triple(dispW, dispH, dispHz)
}

class QuickScreenForegroundService : Service() {

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var discoveryWifiLock: WifiManager.WifiLock? = null
    @Volatile private var multicastLock: WifiManager.MulticastLock? = null
    private var nsdManager: TvServicePublisher? = null
    @Volatile private var destroyed = false
    @Volatile private var directPublishedName: String? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private var displayManager: DisplayManager? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    private var lastMdnsBroadcastName: String = ""
    private var lastMdnsTxtRecords: Map<String, String> = emptyMap()

    lateinit var configRepository: QuickScreenConfigRepository
        private set
    lateinit var coordinator: CastSessionCoordinator
        private set
    lateinit var apkUpdateValidator: ApkUpdateValidator
        private set
    lateinit var webServer: WebAdminServer
        private set
    lateinit var dlnaServer: DlnaMediaRendererServer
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
            onPliRequested = {
                if (::coordinator.isInitialized && ::coreBridge.isInitialized &&
                    coordinator.state.value.state == CastState.CASTING_QSD
                ) {
                    coreBridge.requestKeyframe()
                }
            },
        )
        audioSink = LowLatencyAudioSink(videoPtsMsProvider = { videoDecoder.lastRenderedVideoPtsMs })
        nsdManager = TvServicePublisher(
            getSystemService(Context.NSD_SERVICE) as? NsdManager,
            isWifi = { isDiscoveryWifi(findInterfaceNameForIp(it)) },
            address = { detectLanIpv4() },
            idle = { ::coordinator.isInitialized && discoveryIdle() },
            refreshLock = ::renewMulticastLock,
            mode = { configRepository.current.system.discoveryMode },
        )

        renewMulticastLock()

        val displayCaps = detectTvDisplayCapabilities()
        val (displayW, displayH, displayFps) = displayCaps.displaySpec
        coordinator = CastSessionCoordinator(
            initialConfig = configRepository.current,
            scope = serviceScope,
            appVersion = BuildConfig.VERSION_NAME,
            supportedCodecs = displayCaps.supportedCodecs,
            maxResolution = "${displayW}x${displayH}@${displayFps}",
            codecCapabilities = displayCaps.codecCaps,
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

                override fun onStopDlnaVideo(reason: String) {
                    if (::dlnaServer.isInitialized) {
                        dlnaServer.onSessionStoppedExternally()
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
                    if (::dlnaServer.isInitialized) {
                        dlnaServer.announceAlive()
                    }
                }
            },
            mdnsAdvertiser = object : MdnsAdvertiser {
                override fun publish(broadcastName: String, txtRecords: Map<String, String>) {
                    synchronized(this@QuickScreenForegroundService) {
                        lastMdnsBroadcastName = broadcastName
                        lastMdnsTxtRecords = txtRecords
                        if (::coreBridge.isInitialized && coreBridge.isListening) {
                            reRegisterNsdService(broadcastName, txtRecords, coreBridge.boundTcpPort)
                        }
                    }
                    if (::uxPlayBridge.isInitialized) {
                        uxPlayBridge.updateBroadcastName(broadcastName)
                    }
                    if (::dlnaServer.isInitialized) {
                        dlnaServer.announceAlive()
                    }
                }
            },
        )

        // A sticky service can be recreated without any activity.
        coordinator.updateAppForeground(ActiveRuntime.visible)
        videoDecoder.mirrorSessionActive = { coordinator.state.value.state == CastState.CASTING_AP_MIRROR }
        uxPlayBridge = UxPlayBridge(
            coordinator = coordinator,
            videoDecoder = videoDecoder,
            audioSink = audioSink,
            nsdManager = nsdManager,
            onHlsUrlRequested = { _, _ -> /* Observed reactively by MainActivity via coordinator.state */ },
            onAvailabilityChanged = { avail ->
                // Never take the coordinator lock inside a native DNS callback.
                serviceScope.launch(Dispatchers.Main) {
                    coordinator.updateEngineHealth { cur ->
                        cur.copy(
                            airplayLoaded = avail.nativeLoaded,
                            airplayListening = avail.listening,
                            airplayMdnsPublished = avail.mdnsPublished,
                        )
                    }
                }
            },
        )

        coreBridge = QuickScreenCoreBridge(
            coordinator = coordinator,
            videoDecoder = videoDecoder,
            audioSink = audioSink,
        )
        publishOutputPixels(displayCaps.output)
        coreBridge.setSupportedCodecs(displayCaps.supportedCodecs)

        val cfg = configRepository.current
        val tlsDir = File(filesDir, "tls")
        val qsdStarted = coreBridge.startReceiverWithFallback(
            baseTcpPort = cfg.system.controlPort.takeIf { it > 0 } ?: DEFAULT_CONTROL_PORT,
            deviceId = cfg.deviceId,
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
        if (!qsdStarted) {
            Log.e(TAG, "QuickScreen Direct failed to bind any port near ${cfg.system.controlPort}")
        }

        // Sync initial PIN into AirPlay engine before starting so DNS-SD advertises accurate pw flag (E3)
        activeDisplay.value = displayCaps
        applyMirrorOffer(displayCaps)
        uxPlayBridge.updatePin(coordinator.currentRequiredPin())
        val airplayStarted = uxPlayBridge.start(cfg.resolvedBroadcastName(), cfg.deviceId)
        if (!airplayStarted) {
            Log.w(TAG, "UxPlay AirPlay engine failed to start")
        }
        serviceScope.launch {
            combine(activeDisplay, configRepository.configFlow, coordinator.state) { caps, config, session ->
                // Keep the current session and video handoff on their negotiated mode.
                if (session.state == CastState.IDLE) Triple(caps, config.system.airPlayResolution, config.system.airPlayFps)
                else null
            }.distinctUntilChanged().collect { it?.first?.let(::applyMirrorOffer) }
        }
        val selfTestOk = uxPlayBridge.selfTestCallbacks()
        if (selfTestOk) {
            Log.i(TAG, "UxPlayBridge.nativeSelfTestCallbacks() PASSED")
        } else {
            Log.e(TAG, "UxPlayBridge.nativeSelfTestCallbacks() FAILED")
        }

        dlnaServer = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { configRepository.current.resolvedBroadcastName() },
            deviceIdProvider = { configRepository.current.deviceId },
            lanIpProvider = ::detectLanIpv4,
            preferredHttpPort = DlnaMediaRendererServer.DEFAULT_HTTP_PORT,
            enableSsdp = true,
            logInfo = { Log.i(TAG, "[DlnaMediaRenderer] $it") },
            logWarn = { Log.w(TAG, "[DlnaMediaRenderer] $it") },
        )
        val dlnaStarted = dlnaServer.start()
        Log.i(
            TAG,
            "DlnaMediaRenderer started=$dlnaStarted httpPort=${dlnaServer.actualHttpPort} ssdpBound=${dlnaServer.ssdpBound}",
        )

        val installer = ApkInstaller(applicationContext)
        val (installedVersionCode, installedCertSha256) = extractInstalledApkSigningInfo()
        apkUpdateValidator = ApkUpdateValidator(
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

        if (qsdStarted) {
            reRegisterNsdService(
                broadcastName = lastMdnsBroadcastName.ifBlank { cfg.resolvedBroadcastName() },
                txtRecords = lastMdnsTxtRecords,
                boundPort = coreBridge.boundTcpPort,
            )
        }

        displayManager = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {
                refreshDisplayResolution()
            }

            override fun onDisplayRemoved(displayId: Int) = Unit

            override fun onDisplayChanged(displayId: Int) {
                refreshDisplayResolution()
            }
        }
        displayListener = listener
        runCatching {
            displayManager?.registerDisplayListener(listener, Handler(Looper.getMainLooper()))
        }.onFailure { e ->
            Log.w(TAG, "Failed to register DisplayListener: ${e.message}")
        }

        // Recover when a sender vanishes without closing RTSP or sending TEARDOWN.
        serviceScope.launch {
            coordinator.state.collectLatest { session ->
                if (session.state != CastState.CASTING_AP_AUDIO) return@collectLatest
                while (true) {
                    delay(1_000L)
                    uxPlayBridge.expireIdleAudio(System.nanoTime())
                }
            }
        }
        startDiscoveryMonitor()
        observeForegroundActivation()
        if (qsdStarted) observeDiagnostics()
        ActiveRuntime.attach(this)
    }

    private fun isDiscoveryWifi(iface: String?): Boolean {
        if (iface == null) return false
        if (iface.startsWith("wlan")) return true
        if (iface.startsWith("eth")) return false
        return runCatching {
            val cm = getSystemService(ConnectivityManager::class.java)
            val active = cm?.activeNetwork ?: return false
            cm.getLinkProperties(active)?.interfaceName.equals(iface, ignoreCase = true) &&
                cm.getNetworkCapabilities(active)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        }.getOrDefault(false)
    }

    @Volatile private var discoveryOnWifi = false

    @Synchronized
    private fun updateDiscoveryWifiLock(foreground: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (!foreground || destroyed || !discoveryOnWifi || nsdManager?.selfAnnouncing != true) {
            discoveryWifiLock?.let { runCatching { if (it.isHeld) it.release() } }
            discoveryWifiLock = null
        } else if (discoveryWifiLock == null) {
            val manager = applicationContext.getSystemService(WifiManager::class.java) ?: return
            discoveryWifiLock = runCatching {
                manager.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "QuickScreenDiscovery").apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }.getOrNull()
        }
    }

    @Synchronized
    private fun renewMulticastLock() {
        if (destroyed) return
        val manager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        val fresh = runCatching {
            manager.createMulticastLock("quickscreen_multicast").apply {
                setReferenceCounted(false)
                acquire()
            }
        }.getOrElse {
            Log.w(TAG, "Multicast lock unavailable")
            return
        }
        val old = multicastLock
        multicastLock = fresh
        runCatching { if (old?.isHeld == true) old.release() }
    }

    private fun discoveryIdle() = !destroyed && coordinator.state.value.state == CastState.IDLE && pairingRegistry.pendingRequests.value.isEmpty()

    private fun advertisedServices(): Map<DiscoveryService, DiscoveryEndpoint?> = buildMap {
        if (coreBridge.isListening) put(DiscoveryService.DIRECT, directPublishedName?.let { DiscoveryEndpoint(it, coreBridge.boundTcpPort) })
        if (uxPlayBridge.availability.value.listening) {
            for (service in listOf(DiscoveryService.AIRPLAY, DiscoveryService.RAOP)) {
                put(service, uxPlayBridge.publishedEndpoint(service.type))
            }
        }
    }

    @Volatile private var localDiscoveryCheck = "pending"

    internal fun discoveryStatus(): DiscoveryStatus {
        val current = nsdManager?.status() ?: DiscoveryStatus()
        return current.copy(
            busy = !discoveryIdle(),
            local = localDiscoveryCheck,
            registered = advertisedServices().filterValues { it != null }.keys.map { it.name },
            lockHeld = if (discoveryOnWifi) multicastLock?.isHeld == true else null,
        )
    }

    private fun startDiscoveryMonitor() {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        serviceScope.launch(Dispatchers.IO) {
            val evidence = DiscoveryEvidence()
            var lastProbeSummary = ""
            val watchdog = DiscoveryWatchdog()
            var lastPolicy = configRepository.current.system.discoveryMode
            var nextProbe = SystemClock.elapsedRealtime() + 20_000L
            var lastTick = SystemClock.elapsedRealtime()
            while (isActive && !destroyed) {
                try {
                    val now = SystemClock.elapsedRealtime()
                    // Deep sleep may preserve both the IP and network handle.
                    if (now - lastTick > 30_000L) watchdog.sample(now, null, false, null)
                    lastTick = now
                    val ip = detectLanIpv4()
                    val network = cm?.activeNetwork
                    val iface = if (ip.isBlank()) null else findInterfaceNameForIp(ip)
                    val link = iface?.let { "$it/$ip/${network?.networkHandle}" }
                    val wifi = isDiscoveryWifi(iface)
                    discoveryOnWifi = wifi
                    updateDiscoveryWifiLock(coordinator.state.value.appInForeground)
                    val path = nsdManager?.path
                    var canSwitch = false
                    val missing = if (link != null && discoveryIdle() && now >= nextProbe) {
                        nextProbe = now + 20_000L
                        val services = advertisedServices()
                        val registered = services.mapNotNull { (k, v) -> v?.let { k to it } }.toMap()
                        val replies = runCatching { DiscoveryProbe.query(ip, registered) }.getOrNull()
                        val silent = registered.filter { (type, endpoint) -> replies?.seen(type, endpoint.name) != true }.keys
                        val resolved = replies?.resolved(registered).orEmpty()
                        val lockMissing = wifi && multicastLock?.isHeld != true
                        // An unavailable probe socket or Wi-Fi lock is not proof
                        // that the responder is broken. Registration failures still count.
                        if (lockMissing) renewMulticastLock()
                        canSwitch = nsdManager?.canSwitch == true
                        val failed = if (replies == null || lockMissing) services.keys - registered.keys else {
                            evidence.missing("$link/$path", services.keys, registered.keys, silent, resolved)
                        }
                        localDiscoveryCheck = when {
                            failed.isNotEmpty() -> "missing"
                            replies == null || registered.isEmpty() -> "pending"
                            resolved.containsAll(registered.keys) -> "ok"
                            else -> "partial"
                        }
                        if (BuildConfig.DEBUG) {
                            val summary = "path=$path registered=${registered.keys} local=${registered.keys - silent} resolved=$resolved failed=$failed"
                            if (summary != lastProbeSummary) Log.d(TAG, "Discovery check $summary")
                            lastProbeSummary = summary
                        }
                        failed
                    } else null
                    val planned = watchdog.sample(
                        now, link, discoveryIdle(), missing, wifi,
                        selfAnnouncing = nsdManager?.selfAnnouncing == true,
                        canSwitch = canSwitch,
                    )
                    val policy = configRepository.current.system.discoveryMode
                    val repair = when {
                        planned != null -> planned
                        link == null || !discoveryIdle() || path == null -> null
                        policy != lastPolicy && (path == DiscoveryPath.SYSTEM || (!wifi && policy == DiscoveryMode.AUTO)) ->
                            DiscoveryRepair(DiscoveryService.entries.toSet(), "policy")
                        nsdManager?.rebuildRequested == true -> DiscoveryRepair(DiscoveryService.entries.toSet(), "rebuild")
                        else -> { lastPolicy = policy; null }
                    }
                    if (repair != null && ip == detectLanIpv4() && network == cm?.activeNetwork) {
                        withContext(Dispatchers.Main) {
                            if (discoveryIdle() && path == nsdManager?.path &&
                                (repair.reason != "rebuild" || nsdManager?.rebuildRequested == true)) {
                                if (repair.reason == "policy") lastPolicy = policy
                                refreshDiscovery(repair, wifi)
                            }
                        }
                    }
                } catch (e: Exception) {
                    if (!isActive) break
                    Log.w(TAG, "Discovery check failed: ${e.javaClass.simpleName}")
                }
                delay(5_000L)
            }
        }
    }

    private fun refreshDiscovery(repair: DiscoveryRepair, wifi: Boolean) {
        if (wifi) renewMulticastLock()
        localDiscoveryCheck = "pending"
        if (repair.reason in setOf("rebuild", "switch", "missing")) nsdManager?.noteRepair(repair.reason)
        if (repair.services.size == DiscoveryService.entries.size) nsdManager?.reset(repair.reason)
        // Once reset has been queued, complete the batch or a cast starting between
        // registrations can leave one of the services unpublished until the next repair.
        for (service in repair.services) {
            when (service) {
                DiscoveryService.DIRECT -> synchronized(this) {
                    if (coreBridge.isListening) {
                        // A missing service needs a fresh probe even when its TXT is unchanged.
                        unregisterNsdLocked()
                        reRegisterNsdService(lastMdnsBroadcastName, lastMdnsTxtRecords, coreBridge.boundTcpPort)
                    }
                }
                else -> if (uxPlayBridge.availability.value.listening) uxPlayBridge.refreshAdvertisement(service.type)
            }
        }
        Log.i(TAG, "Discovery refresh reason=${repair.reason} services=${repair.services}")
    }

    private var screenReceiver: BroadcastReceiver? = null

    private fun observeDiagnostics() {
        val power = getSystemService(PowerManager::class.java)
        val interactive = MutableStateFlow(power?.isInteractive == true)
        screenReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                interactive.value = intent?.action == Intent.ACTION_SCREEN_ON && power?.isInteractive == true
            }
        }
        registerReceiver(screenReceiver, IntentFilter(Intent.ACTION_SCREEN_ON).apply {
            addAction(Intent.ACTION_SCREEN_OFF)
        })
        serviceScope.launch {
            combine(
                coordinator.diagnosticsEnabled,
                coordinator.state,
                pairingRegistry.pendingRequests,
                interactive,
            ) { allowed, session, pending, awake ->
                allowed && !destroyed && awake && session.state == CastState.IDLE && pending.isEmpty()
            }.distinctUntilChanged().collect { enabled ->
                coreBridge.setDiagnosticsEnabled(enabled && !destroyed)
            }
        }
    }

    private fun observeForegroundActivation() {
        serviceScope.launch {
            coordinator.state.collect { updateDiscoveryWifiLock(it.appInForeground) }
        }
        serviceScope.launch(Dispatchers.Main) {
            coordinator.observeCastActivation(
                requestLaunch = { bringMainActivityToForeground("cast_session_started") },
                showHint = { blocked ->
                    if (!destroyed) {
                        val hint = if (!blocked) null else if (Build.VERSION.SDK_INT >= 29 && !Settings.canDrawOverlays(this@QuickScreenForegroundService)) {
                            "请打开 QuickScreen 接收投屏，在菜单中开启悬浮窗权限以便自动唤起"
                        } else "请打开 QuickScreen 接收投屏，并检查电视的后台启动限制"
                        if (hint != null) {
                            Log.w(TAG, "Cast waiting for foreground activity")
                            Toast.makeText(this@QuickScreenForegroundService, hint, Toast.LENGTH_LONG).show()
                        }
                        startAsForeground(hint)
                    }
                },
            )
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
            Log.i(TAG, "Requested MainActivity foreground (reason=$reason)")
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

    fun currentDisplaySpec(): Triple<Int, Int, Int> = detectTvDisplaySpec()

    private fun publishOutputPixels(output: Triple<Int, Int, Int>) {
        val (w, h, hz) = output
        if (::coordinator.isInitialized) coordinator.updateDisplayPixels(w, h, hz)
        if (::coreBridge.isInitialized) coreBridge.setDisplayPixels(w, h, hz)
    }

    fun refreshDisplayResolution() {
        val caps = detectTvDisplayCapabilities()
        activeDisplay.value = caps
        publishOutputPixels(caps.output)
        val (w, h, fps) = caps.displaySpec
        if (::coordinator.isInitialized) {
            coordinator.updateMaxResolution(w, h, fps)
            coordinator.updateCodecCapabilities(caps.codecCaps)
            coordinator.updateSupportedCodecs(caps.supportedCodecs)
        }
        if (::coreBridge.isInitialized) {
            coreBridge.setSupportedCodecs(caps.supportedCodecs)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_STICKY

    override fun onDestroy() {
        destroyed = true
        screenReceiver?.let { unregisterReceiver(it) }
        screenReceiver = null
        if (::coreBridge.isInitialized) coreBridge.setDiagnosticsEnabled(false)
        updateDiscoveryWifiLock(false)
        ActiveRuntime.detach(this)
        displayListener?.let { listener ->
            runCatching { displayManager?.unregisterDisplayListener(listener) }
        }
        displayListener = null
        displayManager = null
        unregisterNsdLocked()
        runCatching { if (::dlnaServer.isInitialized) dlnaServer.stop() }
        runCatching { webServer.stop() }
        runCatching { uxPlayBridge.stop() }
        nsdManager?.close()
        runCatching { coreBridge.stopReceiver() }
        synchronized(this) {
            multicastLock?.let { lock ->
                runCatching { if (lock.isHeld) lock.release() }
            }
            multicastLock = null
        }
        videoDecoder.release(clearCsd = true)
        audioSink.stop()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private val activeDisplay = kotlinx.coroutines.flow.MutableStateFlow<TvDisplayCapabilities?>(null)
    @Volatile internal var airPlayOffer = MirrorOffer(1920, 1080, 30)
        private set

    private fun applyMirrorOffer(caps: TvDisplayCapabilities) {
        val offer = mirrorOffer(configRepository.current.system, caps.output) { w, h ->
            // On mixed-capability TVs the sender might still send AVC. Do
            // not infer a 4K AVC decoder from the presence of a HEVC one.
            caps.decoders.filter { it.codec == "h264" }.maxOfOrNull {
                it.supportedRate?.invoke(w, h) ?: 0
            } ?: 0
        }
        uxPlayBridge.configureMirror(offer.width, offer.height, offer.fps)
        airPlayOffer = offer
    }

    private data class TvDisplayCapabilities(
        val output: Triple<Int, Int, Int>,
        val decoders: List<HardwareVideoCodecCap>,
        val displaySpec: Triple<Int, Int, Int>,
        val codecCaps: String,
        val supportedCodecs: List<String>,
    )

    private fun detectTvDisplaySpec(): Triple<Int, Int, Int> =
        detectTvDisplayCapabilities().displaySpec

    private fun detectTvDisplayCapabilities(): TvDisplayCapabilities {
        val wm = getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        @Suppress("DEPRECATION")
        val supported = runCatching {
            wm?.defaultDisplay?.supportedModes?.map {
                DisplayModeCandidate(it.modeId, it.physicalWidth, it.physicalHeight, it.refreshRate)
            }
        }.getOrNull().orEmpty()
        val best = selectBestHdmiDisplayMode(supported)
        val (w, h) = when {
            best != null -> best.width to best.height
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wm != null -> {
                val bounds = wm.maximumWindowMetrics.bounds
                bounds.width() to bounds.height()
            }
            else -> {
                val dm: DisplayMetrics = resources.displayMetrics
                dm.widthPixels to dm.heightPixels
            }
        }
        val longEdge = maxOf(w, h).coerceIn(1280, 8192)
        val shortEdge = minOf(w, h).coerceIn(720, 4320)
        val fps = (best?.refreshRate?.roundToInt() ?: 60).coerceIn(24, 120)
        val decoderCaps = queryHardwareVideoDecoderCaps(longEdge, shortEdge)
        val perCodec = resolvePerCodecCapabilities(
            displayWidth = longEdge,
            displayHeight = shortEdge,
            displayRefreshHz = fps,
            decoderCaps = decoderCaps,
        )
        val unified = perCodec["h265"] ?: perCodec["h264"] ?: perCodec.values.firstOrNull()
            ?: Triple(1920, 1080, minOf(fps, 60))
        // Current HDMI mode can differ from the best supported mode and the UI surface.
        @Suppress("DEPRECATION")
        val output = runCatching {
            val display = wm?.defaultDisplay ?: return@runCatching null
            val mode = display.mode
            val rotated = display.rotation == android.view.Surface.ROTATION_90 ||
                display.rotation == android.view.Surface.ROTATION_270
            val rate = mode.refreshRate.roundToInt().coerceIn(1, 1000)
            if (rotated) Triple(mode.physicalHeight, mode.physicalWidth, rate)
            else Triple(mode.physicalWidth, mode.physicalHeight, rate)
        }.getOrNull() ?: Triple(w, h, fps)
        return TvDisplayCapabilities(
            output = output,
            decoders = decoderCaps,
            displaySpec = unified,
            codecCaps = formatCodecCapabilities(perCodec),
            supportedCodecs = resolveSupportedCodecOrder(perCodec),
        )
    }

    private fun queryHardwareVideoDecoderCaps(displayW: Int, displayH: Int): List<HardwareVideoCodecCap> {
        val targets = listOf(
            MediaFormat.MIMETYPE_VIDEO_HEVC to "h265",
            MediaFormat.MIMETYPE_VIDEO_AVC to "h264",
        )
        val codecInfos = runCatching {
            MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
        }.getOrNull() ?: return emptyList()

        val results = mutableListOf<HardwareVideoCodecCap>()
        for (info in codecInfos) {
            if (info.isEncoder) continue
            val lowerName = info.name.lowercase(Locale.US)
            if (
                lowerName.startsWith("omx.google.") ||
                lowerName.startsWith("c2.android.") ||
                lowerName.contains(".sw.") ||
                lowerName.contains("ffmpeg")
            ) {
                continue
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && info.isSoftwareOnly) {
                continue
            }
            for ((mime, codecLabel) in targets) {
                if (info.supportedTypes.none { it.equals(mime, ignoreCase = true) }) continue
                val videoCaps = runCatching {
                    info.getCapabilitiesForType(mime)?.videoCapabilities
                }.getOrNull() ?: continue
                val maxW = videoCaps.supportedWidths.upper
                val maxH = videoCaps.supportedHeights.upper
                if (maxW <= 0 || maxH <= 0) continue

                val fps4k = if (
                    maxOf(maxW, maxH) >= 3840 &&
                    minOf(maxW, maxH) >= 2160 &&
                    videoCaps.isSizeSupported(3840, 2160)
                ) {
                    runCatching { videoCaps.getSupportedFrameRatesFor(3840, 2160).upper.toInt() }.getOrDefault(30)
                } else {
                    0
                }
                val fps1080 = if (
                    maxOf(maxW, maxH) >= 1920 &&
                    minOf(maxW, maxH) >= 1080 &&
                    videoCaps.isSizeSupported(1920, 1080)
                ) {
                    runCatching { videoCaps.getSupportedFrameRatesFor(1920, 1080).upper.toInt() }.getOrDefault(60)
                } else {
                    runCatching { videoCaps.supportedFrameRates.upper.toInt() }.getOrDefault(60)
                }
                fun rateFor(w: Int, h: Int): Int = runCatching {
                    if (!videoCaps.isSizeSupported(w, h)) 0
                    else videoCaps.getSupportedFrameRatesFor(w, h).upper.toInt()
                }.getOrDefault(0)
                results += HardwareVideoCodecCap(
                    codec = codecLabel,
                    maxWidth = maxW,
                    maxHeight = maxH,
                    maxFpsAt4K = fps4k,
                    maxFpsAt1080p = fps1080,
                    maxFpsAtDisplay = rateFor(displayW, displayH),
                    supportedRate = ::rateFor,
                )
            }
        }
        return results
    }

    private fun detectTvDisplayResolution(): Pair<Int, Int> =
        detectTvDisplaySpec().let { it.first to it.second }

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
                diagnosticsAvailable = { coreBridge.diagnosticsAvailable },
                discoveryStatus = ::discoveryStatus,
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

    @Synchronized
    private fun reRegisterNsdService(
        broadcastName: String,
        txtRecords: Map<String, String>,
        boundPort: Int,
        attempt: Int = 0,
    ) {
        val mgr = nsdManager ?: return
        if (destroyed || boundPort <= 0 || !::webServer.isInitialized) return
        val previous = registrationListener
        val info = NsdServiceInfo().apply {
            serviceName = directMdnsInstanceName(broadcastName)
            serviceType = "_quickscreen._tcp."
            port = boundPort
            for ((k, v) in txtRecords) {
                setAttribute(k, v)
            }
            setAttribute("web_port", webServer.actualPort.toString())
            coreBridge.certSha256?.takeIf { it.isNotBlank() }?.let { setAttribute("cert", it) }
        }
        val listener = object : NsdManager.RegistrationListener {
            private fun published(name: String?) {
                synchronized(this@QuickScreenForegroundService) {
                    if (registrationListener === this) directPublishedName = name
                }
            }

            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                published(serviceInfo.serviceName)
                Log.i(TAG, "Direct mDNS registered on port $boundPort")
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                published(null)
                Log.w(TAG, "Direct mDNS register failed: $errorCode")
                if (attempt >= 5) return
                val failed = this
                serviceScope.launch {
                    delay(1000L shl attempt)
                    synchronized(this@QuickScreenForegroundService) {
                        if (registrationListener === failed) {
                            reRegisterNsdService(broadcastName, txtRecords, boundPort, attempt + 1)
                        }
                    }
                }
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) = published(null)
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }
        directPublishedName = null
        registrationListener = listener
        runCatching { mgr.registerService(info, listener, previous) }
            .onFailure { listener.onRegistrationFailed(info, NsdManager.FAILURE_INTERNAL_ERROR) }
    }

    @Synchronized
    private fun unregisterNsdLocked() {
        val listener = registrationListener ?: return
        directPublishedName = null
        registrationListener = null
        runCatching { nsdManager?.unregisterService(listener) }
    }

    private fun startAsForeground(hint: String? = null) {
        val channelId = "quickscreen_service"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val mgr = getSystemService(NotificationManager::class.java)
            mgr?.createNotificationChannel(
                NotificationChannel(channelId, "QuickScreen Receiver", NotificationManager.IMPORTANCE_LOW),
            )
        }
        val notification = NotificationCompat.Builder(this, channelId)
            .setContentTitle(if (hint == null) "QuickScreen 投屏服务运行中" else "打开 QuickScreen 接收投屏")
            .setContentText(hint ?: "等待 Direct、AirPlay 或 DLNA 连接")
            .setContentIntent(PendingIntent.getActivity(
                this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            ))
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setPriority(NotificationCompat.PRIORITY_LOW)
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

        private fun findInterfaceNameForIp(lanIp: String): String? {
            if (lanIp.isBlank()) return null
            val interfaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }.getOrNull().orEmpty()
            for (iface in interfaces) {
                if (!iface.isUp || iface.isLoopback) continue
                for (addr in iface.inetAddresses.toList()) {
                    if (addr is Inet4Address && addr.hostAddress == lanIp) {
                        return iface.name?.lowercase(Locale.US)
                    }
                }
            }
            return null
        }

        fun detectNetworkConnectionInfo(
            context: Context,
            lanIp: String = detectLanIpv4(),
        ): TvNetworkConnectionInfo {
            val appCtx = context.applicationContext
            val cm = appCtx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val caps = runCatching {
                cm?.activeNetwork?.let { activeNet -> cm.getNetworkCapabilities(activeNet) }
            }.getOrNull()
            val ifaceName = findInterfaceNameForIp(lanIp)

            val isEthernet = caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true ||
                ifaceName?.startsWith("eth") == true
            if (isEthernet) {
                return TvNetworkConnectionInfo(transport = TvNetworkTransport.ETHERNET)
            }

            val isWifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true ||
                ifaceName?.startsWith("wlan") == true
            if (isWifi) {
                @Suppress("DEPRECATION")
                val wifiInfo = runCatching {
                    (appCtx.getSystemService(Context.WIFI_SERVICE) as? WifiManager)?.connectionInfo
                }.getOrNull()
                val cleanSsid = sanitizeWifiSsid(wifiInfo?.ssid)
                val band = when (wifiInfo?.frequency) {
                    in 2400..2499 -> "2.4G"
                    in 4900..5899 -> "5G"
                    in 5925..7125 -> "6G"
                    else -> null
                }
                val speed = wifiInfo?.linkSpeed?.takeIf { it > 0 }
                return TvNetworkConnectionInfo(
                    transport = TvNetworkTransport.WIFI,
                    ssid = cleanSsid,
                    bandLabel = band,
                    linkSpeedMbps = speed,
                )
            }

            return if (lanIp.isNotBlank()) {
                TvNetworkConnectionInfo(transport = TvNetworkTransport.OTHER)
            } else {
                TvNetworkConnectionInfo(transport = TvNetworkTransport.DISCONNECTED)
            }
        }
    }
}

object ActiveRuntime {
    // Service and activity lifecycle callbacks run on the main thread.
    var visible = false
        private set

    fun setReceiverVisible(value: Boolean) {
        visible = value
        service?.coordinator?.updateAppForeground(value)
    }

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
