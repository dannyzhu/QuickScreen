package com.quickscreen.tv.dlna

import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.SessionAdmission
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URI
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

sealed interface DlnaRemoteCommand {
    val sessionId: String

    data class Scrub(val positionMs: Long, override val sessionId: String) : DlnaRemoteCommand
    data class SetRate(val rate: Float, override val sessionId: String) : DlnaRemoteCommand
    data class SetVolume(val volumePercent: Int, override val sessionId: String) : DlnaRemoteCommand
    data class SetMuted(val muted: Boolean, override val sessionId: String) : DlnaRemoteCommand
    data class Stop(override val sessionId: String) : DlnaRemoteCommand
}

internal fun inferDlnaPlatformFromHeaders(headers: Map<String, String>): String {
    val ua = headers.entries.firstOrNull { it.key.equals("user-agent", ignoreCase = true) }?.value.orEmpty()
    val av = headers.entries.firstOrNull { it.key.equals("x-av-client-info", ignoreCase = true) }?.value.orEmpty()
    val combined = "$ua $av".trim()
    val lower = combined.lowercase(Locale.US)
    return when {
        lower.contains("iphone") || lower.contains("ipad") || lower.contains("ios") || lower.contains("cfnetwork") || lower.contains("darwin") -> "iOS (DLNA)"
        lower.contains("harmony") || lower.contains("hms") -> "HarmonyOS (DLNA)"
        lower.contains("android") -> "Android (DLNA)"
        lower.contains("windows") -> "Windows (DLNA)"
        lower.contains("macintosh") || lower.contains("mac os") -> "macOS (DLNA)"
        else -> "DLNA 客户端"
    }
}

internal fun resolveDlnaControllerIdentity(remoteIp: String, headers: Map<String, String>): String? {
    val ip = remoteIp.trim()
    if (ip.isEmpty()) return null
    val ua = headers["user-agent"]
        ?: headers.entries.firstOrNull { it.key.equals("user-agent", ignoreCase = true) }?.value
    val avClient = headers["x-av-client-info"]
        ?: headers.entries.firstOrNull { it.key.equals("x-av-client-info", ignoreCase = true) }?.value
    val dlnaClient = headers["x-dlna-client"]
        ?: headers.entries.firstOrNull { it.key.equals("x-dlna-client", ignoreCase = true) }?.value
    val clientToken = listOf(ua, avClient, dlnaClient)
        .filter { !it.isNullOrBlank() }
        .joinToString("|") { it!!.trim() }
    if (clientToken.isEmpty()) return null

    val isLoopback = ip == "127.0.0.1" ||
        ip == "::1" ||
        ip == "0:0:0:0:0:0:0:1" ||
        ip.startsWith("127.")
    val normalizedIp = if (isLoopback) "loopback" else ip
    return "$normalizedIp|$clientToken"
}

private val GENA_CALLBACK_BRACKET_REGEX = Regex("<([^>]+)>")

internal fun parseLiteralIpAddress(rawHost: String): InetAddress? {
    var host = rawHost.trim()
    if (host.isEmpty()) return null
    val isBracketed = host.startsWith("[") && host.endsWith("]")
    if (isBracketed) {
        host = host.substring(1, host.length - 1)
    }
    val zoneIdx = host.indexOf('%')
    if (zoneIdx >= 0) {
        if (!host.contains(':')) return null
        val zone = host.substring(zoneIdx + 1)
        if (zone.isEmpty()) return null
        host = host.substring(0, zoneIdx)
    }
    if (host.isEmpty()) return null

    return if (host.contains(':')) {
        parseIpv6LiteralBytes(host)?.let { bytes ->
            runCatching { InetAddress.getByAddress(bytes) }.getOrNull()
        }
    } else {
        if (isBracketed) return null
        parseIpv4LiteralBytes(host)?.let { bytes ->
            runCatching { InetAddress.getByAddress(bytes) }.getOrNull()
        }
    }
}

private fun parseIpv4LiteralBytes(host: String): ByteArray? {
    val parts = host.split('.')
    if (parts.size != 4) return null
    val bytes = ByteArray(4)
    for (i in 0 until 4) {
        val part = parts[i]
        if (part.isEmpty() || part.length > 3) return null
        if (part.length > 1 && part[0] == '0') return null
        var value = 0
        for (ch in part) {
            if (ch !in '0'..'9') return null
            value = value * 10 + (ch - '0')
        }
        if (value !in 0..255) return null
        bytes[i] = value.toByte()
    }
    return bytes
}

private fun parseIpv6LiteralBytes(host: String): ByteArray? {
    if (host.contains(":::")) return null
    val doubleColonIdx = host.indexOf("::")
    if (doubleColonIdx >= 0 && host.indexOf("::", doubleColonIdx + 2) >= 0) return null

    val leftStr: String
    val rightStr: String
    if (doubleColonIdx >= 0) {
        leftStr = host.substring(0, doubleColonIdx)
        rightStr = host.substring(doubleColonIdx + 2)
    } else {
        leftStr = host
        rightStr = ""
    }

    val leftGroups = if (leftStr.isEmpty()) emptyList() else leftStr.split(':')
    val rightGroups = if (rightStr.isEmpty()) emptyList() else rightStr.split(':')
    if (leftGroups.any { it.isEmpty() } || rightGroups.any { it.isEmpty() }) return null

    var embeddedIpv4: ByteArray? = null
    val leftHexGroups: List<String>
    val rightHexGroups: List<String>
    if (rightGroups.isNotEmpty() && rightGroups.last().contains('.')) {
        embeddedIpv4 = parseIpv4LiteralBytes(rightGroups.last()) ?: return null
        leftHexGroups = leftGroups
        rightHexGroups = rightGroups.dropLast(1)
    } else if (doubleColonIdx < 0 && leftGroups.isNotEmpty() && leftGroups.last().contains('.')) {
        embeddedIpv4 = parseIpv4LiteralBytes(leftGroups.last()) ?: return null
        leftHexGroups = leftGroups.dropLast(1)
        rightHexGroups = emptyList()
    } else {
        leftHexGroups = leftGroups
        rightHexGroups = rightGroups
    }

    fun parseHexGroup(group: String): Int? {
        if (group.isEmpty() || group.length > 4) return null
        var v = 0
        for (ch in group) {
            val d = when (ch) {
                in '0'..'9' -> ch - '0'
                in 'a'..'f' -> ch - 'a' + 10
                in 'A'..'F' -> ch - 'A' + 10
                else -> return null
            }
            v = (v shl 4) or d
        }
        return v
    }

    val leftVals = leftHexGroups.map { parseHexGroup(it) ?: return null }
    val rightVals = rightHexGroups.map { parseHexGroup(it) ?: return null }
    val ipv4GroupCount = if (embeddedIpv4 != null) 2 else 0
    val totalExplicitGroups = leftVals.size + rightVals.size + ipv4GroupCount

    if (doubleColonIdx >= 0) {
        if (totalExplicitGroups >= 8) return null
    } else {
        if (totalExplicitGroups != 8) return null
    }

    val zeroGroups = 8 - totalExplicitGroups
    val bytes = ByteArray(16)
    var pos = 0
    for (v in leftVals) {
        bytes[pos++] = (v ushr 8).toByte()
        bytes[pos++] = (v and 0xFF).toByte()
    }
    pos += zeroGroups * 2
    for (v in rightVals) {
        bytes[pos++] = (v ushr 8).toByte()
        bytes[pos++] = (v and 0xFF).toByte()
    }
    if (embeddedIpv4 != null) {
        System.arraycopy(embeddedIpv4, 0, bytes, pos, 4)
    }
    return bytes
}

internal fun isAllowedLanOrLoopbackAddress(addr: InetAddress): Boolean {
    if (addr.isAnyLocalAddress || addr.isMulticastAddress) return false
    if (addr.isLoopbackAddress || addr.isSiteLocalAddress || addr.isLinkLocalAddress) return true
    val bytes = addr.address
    // RFC 4193 IPv6 Unique Local Address (fc00::/7)
    if (bytes.size == 16 && (bytes[0].toInt() and 0xFE) == 0xFC) return true
    return false
}

internal fun validateSafeGenaCallbackUrls(rawHeader: String, subscriberRemoteIp: String): List<URI>? {
    val remoteAddr = parseLiteralIpAddress(subscriberRemoteIp) ?: return null
    if (!isAllowedLanOrLoopbackAddress(remoteAddr)) return null

    val matches = GENA_CALLBACK_BRACKET_REGEX.findAll(rawHeader).toList()
    if (matches.isEmpty()) return null
    if (GENA_CALLBACK_BRACKET_REGEX.replace(rawHeader, "").trim().isNotEmpty()) return null

    val uris = mutableListOf<URI>()
    for (match in matches) {
        val candidate = match.groupValues[1].trim()
        val uri = runCatching { URI(candidate) }.getOrNull() ?: return null
        if (!uri.scheme.equals("http", ignoreCase = true)) return null
        if (uri.rawUserInfo != null) return null
        val rawHost = uri.host ?: return null
        val effectivePort = if (uri.port == -1) 80 else uri.port
        if (effectivePort !in 1..65535) return null
        val callbackAddr = parseLiteralIpAddress(rawHost) ?: return null
        if (!isAllowedLanOrLoopbackAddress(callbackAddr)) return null
        if (callbackAddr != remoteAddr) return null
        uris += uri
    }
    return if (uris.isEmpty()) null else uris
}

/**
 * Dependency-free UPnP / DLNA MediaRenderer:1 (DMR-1.50) receiver.
 *
 * Implements:
 * - SSDP multicast discovery (`239.255.255.250:1900`, `M-SEARCH` replies + `NOTIFY ssdp:alive` / `ssdp:byebye`)
 * - Pure `ServerSocket` HTTP/1.1 endpoint serving `/dlna/device.xml`, SCPD XMLs, GENA `SUBSCRIBE`/`UNSUBSCRIBE`,
 *   and SOAP control endpoints for `AVTransport:1`, `RenderingControl:1`, and `ConnectionManager:1`.
 */
class DlnaMediaRendererServer(
    private val coordinator: CastSessionCoordinator,
    private val broadcastNameProvider: () -> String,
    private val deviceIdProvider: () -> String,
    private val lanIpProvider: () -> String,
    private val preferredHttpPort: Int = DEFAULT_HTTP_PORT,
    private val enableSsdp: Boolean = true,
    private val logInfo: (String) -> Unit = {},
    private val logWarn: (String) -> Unit = {},
    private val pausedClientIdleTimeoutMs: Long = DEFAULT_PAUSED_CLIENT_IDLE_TIMEOUT_MS,
    private val unsubscribePauseGraceMs: Long = DEFAULT_UNSUBSCRIBE_PAUSE_GRACE_MS,
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    private val running = AtomicBoolean(false)
    private val stateLock = Any()
    private val bootId = AtomicInteger((System.currentTimeMillis() / 1_000L).toInt().coerceAtLeast(1))

    @Volatile
    var actualHttpPort: Int = 0
        private set

    @Volatile
    var ssdpBound: Boolean = false
        private set

    private data class GenaSubscription(
        val sid: String,
        val servicePath: String,
        val controllerIdentity: String?,
        val callbackUrls: List<URI>,
        var expiresAtMs: Long,
        var seq: Long = 0L,
        var boundSessionId: String?,
    )

    private data class GenaNotifyTask(
        val sid: String,
        val seq: Long,
        val callbackUrls: List<URI>,
        val bodyXml: String,
    )

    private var httpServerSocket: ServerSocket? = null
    private var httpAcceptThread: Thread? = null
    private var httpExecutor: ExecutorService? = null
    private var genaExecutor: ExecutorService? = null

    private var ssdpMulticastSocket: MulticastSocket? = null
    private var ssdpFallbackSocket: DatagramSocket? = null
    private var ssdpListenThread: Thread? = null
    private var ssdpAnnounceThread: Thread? = null
    private var sessionWatchdogThread: Thread? = null

    private val subscriptions = LinkedHashMap<String, GenaSubscription>()

    private var ownedSessionId: String? = null
    private var ownedMediaGeneration: Long = 0L
    private var ownedPlaybackEpoch: Long = 0L
    private var ownedControllerIdentity: String? = null
    private var currentUri: String = ""
    private var currentUriMetaData: String = ""
    private var transportState: String = "STOPPED"
    private var positionMs: Long = 0L
    private var durationMs: Long = 0L
    private var volumePercent: Int = 100
    private var muted: Boolean = false
    private var lastOwnerActivityAtMs: Long = 0L
    private var pausedByRemoteClient: Boolean = false
    private var pausedByRemoteAtMs: Long = 0L
    private var ownerUnsubscribedAtMs: Long = 0L

    internal var beforeStopLockHookForTest: ((String) -> Unit)? = null

    @Volatile
    var activeControllerIp: String? = null
        private set

    @Volatile
    var activeControllerPlatform: String? = null
        private set

    private val _remoteCommands = MutableSharedFlow<DlnaRemoteCommand>(extraBufferCapacity = 32)
    val remoteCommands: SharedFlow<DlnaRemoteCommand> = _remoteCommands.asSharedFlow()

    val udn: String
        get() = computeDeterministicUdn(deviceIdProvider())

    fun start(): Boolean {
        if (!running.compareAndSet(false, true)) return true

        val boundSocket = bindHttpServerSocket()
        if (boundSocket == null) {
            running.set(false)
            logWarn("Failed to bind DLNA HTTP server near port $preferredHttpPort")
            return false
        }

        httpServerSocket = boundSocket
        actualHttpPort = boundSocket.localPort
        httpExecutor = Executors.newCachedThreadPool { runnable ->
            Thread(runnable, "qs-dlna-http-worker").apply { isDaemon = true }
        }
        genaExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "qs-dlna-gena").apply { isDaemon = true }
        }
        httpAcceptThread = Thread(::httpAcceptLoop, "qs-dlna-http-accept").apply {
            isDaemon = true
            start()
        }
        sessionWatchdogThread = Thread(::sessionWatchdogLoop, "qs-dlna-watchdog").apply {
            isDaemon = true
            start()
        }

        if (enableSsdp) {
            startSsdp()
        }

        logInfo("DLNA MediaRenderer started: httpPort=$actualHttpPort ssdpBound=$ssdpBound udn=$udn")
        return true
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) return

        if (enableSsdp) {
            runCatching { sendSsdpByeBye() }
        }

        runCatching { ssdpMulticastSocket?.close() }
        ssdpMulticastSocket = null
        runCatching { ssdpFallbackSocket?.close() }
        ssdpFallbackSocket = null
        ssdpBound = false

        ssdpListenThread?.interrupt()
        ssdpListenThread = null
        ssdpAnnounceThread?.interrupt()
        ssdpAnnounceThread = null
        sessionWatchdogThread?.interrupt()
        sessionWatchdogThread = null

        runCatching { httpServerSocket?.close() }
        httpServerSocket = null
        httpAcceptThread?.interrupt()
        httpAcceptThread = null
        httpExecutor?.shutdownNow()
        httpExecutor = null
        genaExecutor?.shutdownNow()
        genaExecutor = null
        actualHttpPort = 0

        synchronized(stateLock) {
            subscriptions.clear()
            ownedSessionId = null
            ownedMediaGeneration = 0L
            ownedPlaybackEpoch += 1L
            ownedControllerIdentity = null
            activeControllerIp = null
            activeControllerPlatform = null
            currentUri = ""
            currentUriMetaData = ""
            transportState = "STOPPED"
            positionMs = 0L
            durationMs = 0L
            lastOwnerActivityAtMs = 0L
            pausedByRemoteClient = false
            pausedByRemoteAtMs = 0L
            ownerUnsubscribedAtMs = 0L
        }
        logInfo("DLNA MediaRenderer stopped")
    }

    fun announceAlive() {
        if (!running.get() || !enableSsdp) return
        bootId.incrementAndGet()
        val executor = httpExecutor
        val task = Runnable {
            if (!running.get()) return@Runnable
            if (isDiscoverySuppressed()) {
                runCatching { sendSsdpByeBye() }
            } else {
                sendSsdpAliveBurst(burstCount = 3, spacingMs = 150L)
            }
        }
        if (executor != null && !executor.isShutdown) {
            runCatching { executor.execute(task) }
        } else {
            task.run()
        }
    }

    fun reportPlaybackState(isPlaying: Boolean, positionMs: Long, durationMs: Long) {
        synchronized(stateLock) {
            val activeOwned = ownedSessionId ?: return
            if (coordinator.state.value.sessionId != activeOwned) return
            this.positionMs = positionMs.coerceAtLeast(0L)
            this.durationMs = durationMs.coerceAtLeast(0L)
            if (isPlaying) {
                pausedByRemoteClient = false
                pausedByRemoteAtMs = 0L
            }
            val prevState = transportState
            transportState = when {
                isPlaying -> "PLAYING"
                transportState == "TRANSITIONING" && this.positionMs == 0L -> "TRANSITIONING"
                else -> "PAUSED_PLAYBACK"
            }
            if (transportState != prevState) {
                enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
            }
        }
    }

    fun onSessionStoppedExternally() {
        synchronized(stateLock) {
            val activeSnap = coordinator.state.value
            if (
                ownedSessionId != null &&
                activeSnap.state == CastState.CASTING_AP_VIDEO &&
                activeSnap.activeMode == "dlna_video" &&
                activeSnap.sessionId == ownedSessionId
            ) {
                return
            }
            val hadSessionOrState = ownedSessionId != null || transportState != "STOPPED" || currentUri.isNotEmpty()
            ownedSessionId = null
            ownedMediaGeneration = 0L
            ownedPlaybackEpoch += 1L
            ownedControllerIdentity = null
            activeControllerIp = null
            activeControllerPlatform = null
            currentUri = ""
            currentUriMetaData = ""
            transportState = "STOPPED"
            positionMs = 0L
            durationMs = 0L
            lastOwnerActivityAtMs = 0L
            pausedByRemoteClient = false
            pausedByRemoteAtMs = 0L
            ownerUnsubscribedAtMs = 0L
            if (hadSessionOrState && activeSnap.activeMode != "dlna_video") {
                enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
            }
        }
    }

    private fun stopOwnedDlnaSession(
        expectedSessionId: String,
        expectedEpoch: Long,
        reason: String,
    ): Boolean {
        beforeStopLockHookForTest?.invoke(reason)
        val matchedMediaGen: Long = synchronized(stateLock) {
            if (ownedSessionId != expectedSessionId || ownedPlaybackEpoch != expectedEpoch) {
                return false
            }
            val mediaGen = ownedMediaGeneration
            ownedSessionId = null
            ownedMediaGeneration = 0L
            ownedPlaybackEpoch += 1L
            ownedControllerIdentity = null
            activeControllerIp = null
            activeControllerPlatform = null
            currentUri = ""
            currentUriMetaData = ""
            transportState = "STOPPED"
            positionMs = 0L
            durationMs = 0L
            lastOwnerActivityAtMs = 0L
            pausedByRemoteClient = false
            pausedByRemoteAtMs = 0L
            ownerUnsubscribedAtMs = 0L
            enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
            mediaGen
        }
        logInfo("DLNA session ended ($reason): sessionId=$expectedSessionId")
        val ended = coordinator.endSession(
            sessionId = expectedSessionId,
            reason = reason,
            expectedMediaGeneration = matchedMediaGen.takeIf { it > 0L },
        )
        if (ended) {
            _remoteCommands.tryEmit(DlnaRemoteCommand.Stop(sessionId = expectedSessionId))
        }
        return ended
    }

    private fun sessionWatchdogLoop() {
        val pollIntervalMs = minOf(
            500L,
            (minOf(pausedClientIdleTimeoutMs, unsubscribePauseGraceMs) / 2L).coerceAtLeast(25L),
        )
        while (running.get()) {
            try {
                Thread.sleep(pollIntervalMs)
            } catch (_: InterruptedException) {
                if (!running.get()) break
            }
            if (!running.get()) break

            val stopTarget: Triple<String, Long, String>? = synchronized(stateLock) {
                val activeOwned = ownedSessionId
                if (activeOwned != null && coordinator.state.value.sessionId == activeOwned && pausedByRemoteClient) {
                    val now = clockMs()
                    val reason = when {
                        ownerUnsubscribedAtMs > 0L &&
                            now - ownerUnsubscribedAtMs >= unsubscribePauseGraceMs &&
                            now - lastOwnerActivityAtMs >= unsubscribePauseGraceMs ->
                            "dlna_unsubscribe_after_pause"
                        now - lastOwnerActivityAtMs >= pausedClientIdleTimeoutMs ->
                            "dlna_paused_client_idle_timeout"
                        else -> null
                    }
                    if (reason != null) Triple(activeOwned, ownedPlaybackEpoch, reason) else null
                } else {
                    null
                }
            }
            if (stopTarget != null) {
                stopOwnedDlnaSession(stopTarget.first, stopTarget.second, stopTarget.third)
            }
        }
    }

    private fun bindHttpServerSocket(): ServerSocket? {
        if (preferredHttpPort == 0) {
            return runCatching {
                ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress("0.0.0.0", 0))
                }
            }.getOrNull()
        }
        for (port in preferredHttpPort..(preferredHttpPort + HTTP_PORT_FALLBACK_SPAN)) {
            val bound = runCatching {
                ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress("0.0.0.0", port))
                }
            }.getOrNull()
            if (bound != null) return bound
        }
        return null
    }

    private fun httpAcceptLoop() {
        val server = httpServerSocket ?: return
        while (running.get() && !server.isClosed) {
            try {
                val client = server.accept()
                val executor = httpExecutor
                if (executor != null && !executor.isShutdown) {
                    executor.execute { handleHttpClient(client) }
                } else {
                    runCatching { client.close() }
                }
            } catch (_: SocketException) {
                if (!running.get()) break
            } catch (e: Exception) {
                if (running.get()) {
                    logWarn("DLNA HTTP accept error: ${e.message}")
                }
            }
        }
    }

    private fun handleHttpClient(socket: Socket) {
        socket.use { conn ->
            runCatching {
                conn.soTimeout = HTTP_SOCKET_TIMEOUT_MS
                val remoteIp = conn.inetAddress?.hostAddress.orEmpty()
                val request = parseHttpRequest(BufferedInputStream(conn.getInputStream()), remoteIp) ?: return@runCatching
                val response = routeHttpRequest(request)
                val out = conn.getOutputStream()
                out.write(response)
                out.flush()
            }.onFailure { e ->
                if (running.get() && e !is SocketTimeoutException) {
                    logWarn("DLNA HTTP client error: ${e.message}")
                }
            }
        }
    }

    private data class HttpRequest(
        val method: String,
        val path: String,
        val headers: Map<String, String>,
        val body: String,
        val remoteIp: String = "",
    )

    private fun parseHttpRequest(input: InputStream, remoteIp: String = ""): HttpRequest? {
        val headerBuf = ByteArrayOutputStream()
        var state = 0
        while (headerBuf.size() < MAX_HEADER_BYTES) {
            val b = input.read()
            if (b == -1) return null
            headerBuf.write(b)
            state = when {
                state == 0 && b == '\r'.code -> 1
                state == 1 && b == '\n'.code -> 2
                state == 2 && b == '\r'.code -> 3
                state == 3 && b == '\n'.code -> 4
                b == '\r'.code -> 1
                else -> 0
            }
            if (state == 4) break
        }
        if (state != 4) return null

        val headerText = headerBuf.toString(StandardCharsets.ISO_8859_1.name())
        val lines = headerText.split("\r\n")
        val requestLine = lines.firstOrNull()?.trim().orEmpty()
        val parts = requestLine.split(" ")
        if (parts.size < 2) return null

        val method = parts[0].uppercase(Locale.US)
        val rawTarget = parts[1]
        val path = rawTarget.substringBefore('?')
        val headers = LinkedHashMap<String, String>()
        for (i in 1 until lines.size) {
            val line = lines[i]
            if (line.isEmpty()) break
            val colon = line.indexOf(':')
            if (colon > 0) {
                val key = line.substring(0, colon).trim().lowercase(Locale.US)
                val value = line.substring(colon + 1).trim()
                headers[key] = value
            }
        }

        val bodyBytes = when {
            headers["transfer-encoding"]?.contains("chunked", ignoreCase = true) == true -> readChunkedBody(input)
            else -> {
                val contentLength = headers["content-length"]?.toIntOrNull()?.coerceIn(0, MAX_BODY_BYTES) ?: 0
                if (contentLength > 0) readExactBytes(input, contentLength) else ByteArray(0)
            }
        }
        val body = String(bodyBytes, StandardCharsets.UTF_8)
        return HttpRequest(method = method, path = path, headers = headers, body = body, remoteIp = remoteIp)
    }

    private fun readExactBytes(input: InputStream, length: Int): ByteArray {
        val out = ByteArray(length)
        var offset = 0
        while (offset < length) {
            val read = input.read(out, offset, length - offset)
            if (read <= 0) break
            offset += read
        }
        return if (offset == length) out else out.copyOf(offset)
    }

    private fun readChunkedBody(input: InputStream): ByteArray {
        val out = ByteArrayOutputStream()
        while (out.size() < MAX_BODY_BYTES) {
            val sizeLine = readLineCrlf(input) ?: break
            val chunkSize = sizeLine.substringBefore(';').trim().toIntOrNull(16) ?: break
            if (chunkSize <= 0) break
            val clamped = chunkSize.coerceAtMost(MAX_BODY_BYTES - out.size())
            val chunk = readExactBytes(input, clamped)
            out.write(chunk)
            readLineCrlf(input) // trailing CRLF
            if (clamped < chunkSize) break
        }
        return out.toByteArray()
    }

    private fun readLineCrlf(input: InputStream): String? {
        val buf = ByteArrayOutputStream()
        var prevCr = false
        while (buf.size() < 4096) {
            val b = input.read()
            if (b == -1) return if (buf.size() == 0) null else buf.toString(StandardCharsets.ISO_8859_1.name())
            if (b == '\n'.code) {
                val raw = buf.toByteArray()
                val end = if (prevCr && raw.isNotEmpty()) raw.size - 1 else raw.size
                return String(raw, 0, end, StandardCharsets.ISO_8859_1)
            }
            prevCr = (b == '\r'.code)
            buf.write(b)
        }
        return buf.toString(StandardCharsets.ISO_8859_1.name())
    }

    internal fun dispatchHttpRequestForTest(
        method: String,
        path: String,
        headers: Map<String, String> = emptyMap(),
        body: String = "",
        remoteIp: String = "127.0.0.1",
    ): String {
        val normalizedHeaders = LinkedHashMap<String, String>(headers.size)
        for ((k, v) in headers) {
            normalizedHeaders[k.trim().lowercase(Locale.US)] = v.trim()
        }
        val bytes = routeHttpRequest(
            HttpRequest(
                method = method.uppercase(Locale.US),
                path = path,
                headers = normalizedHeaders,
                body = body,
                remoteIp = remoteIp,
            ),
        )
        return String(bytes, StandardCharsets.UTF_8)
    }

    private fun routeHttpRequest(req: HttpRequest): ByteArray {
        return when {
            (req.method == "GET" || req.method == "HEAD") && req.path == DEVICE_XML_PATH -> {
                buildHttpResponse(
                    statusCode = 200,
                    reason = "OK",
                    contentType = XML_CONTENT_TYPE,
                    body = if (req.method == "HEAD") "" else buildDeviceDescriptionXml(),
                )
            }
            (req.method == "GET" || req.method == "HEAD") && req.path == SCPD_AVTRANSPORT_PATH -> {
                buildHttpResponse(200, "OK", XML_CONTENT_TYPE, if (req.method == "HEAD") "" else SCPD_AVTRANSPORT_XML)
            }
            (req.method == "GET" || req.method == "HEAD") && req.path == SCPD_RENDERINGCONTROL_PATH -> {
                buildHttpResponse(200, "OK", XML_CONTENT_TYPE, if (req.method == "HEAD") "" else SCPD_RENDERINGCONTROL_XML)
            }
            (req.method == "GET" || req.method == "HEAD") && req.path == SCPD_CONNECTIONMANAGER_PATH -> {
                buildHttpResponse(200, "OK", XML_CONTENT_TYPE, if (req.method == "HEAD") "" else SCPD_CONNECTIONMANAGER_XML)
            }
            req.method == "SUBSCRIBE" && req.path.startsWith("/dlna/event/") -> {
                handleGenaSubscribe(req)
            }
            req.method == "UNSUBSCRIBE" && req.path.startsWith("/dlna/event/") -> {
                handleGenaUnsubscribe(req)
            }
            req.method == "POST" && req.path == CONTROL_AVTRANSPORT_PATH -> {
                handleAvTransportControl(req)
            }
            req.method == "POST" && req.path == CONTROL_RENDERINGCONTROL_PATH -> {
                handleRenderingControl(req)
            }
            req.method == "POST" && req.path == CONTROL_CONNECTIONMANAGER_PATH -> {
                handleConnectionManagerControl(req)
            }
            else -> buildHttpResponse(404, "Not Found", "text/plain; charset=utf-8", "Not Found")
        }
    }

    private fun isSupportedEventPath(path: String): Boolean =
        path == EVENT_AVTRANSPORT_PATH ||
            path == EVENT_RENDERINGCONTROL_PATH ||
            path == EVENT_CONNECTIONMANAGER_PATH

    private fun parseGenaTimeoutSec(rawHeader: String?): Int {
        val trimmed = rawHeader?.trim().orEmpty()
        if (trimmed.isEmpty()) return DEFAULT_GENA_TIMEOUT_SEC
        val suffix = if (trimmed.startsWith("Second-", ignoreCase = true)) {
            trimmed.substring("Second-".length).trim()
        } else {
            trimmed
        }
        if (suffix.equals("infinite", ignoreCase = true)) return DEFAULT_GENA_TIMEOUT_SEC
        val parsed = suffix.toIntOrNull() ?: return DEFAULT_GENA_TIMEOUT_SEC
        return parsed.coerceIn(MIN_GENA_TIMEOUT_SEC, MAX_GENA_TIMEOUT_SEC)
    }

    private fun pruneExpiredSubscriptionsLocked(nowMs: Long) {
        val iterator = subscriptions.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next()
            if (nowMs >= entry.value.expiresAtMs) {
                iterator.remove()
            }
        }
    }

    private fun isSubscriptionOwnedByActiveSessionLocked(sub: GenaSubscription): Boolean {
        val activeSid = ownedSessionId ?: return false
        val snap = coordinator.state.value
        if (snap.state != CastState.CASTING_AP_VIDEO || snap.activeMode != "dlna_video" || snap.sessionId != activeSid) {
            return false
        }
        return sub.boundSessionId != null && sub.boundSessionId == activeSid
    }

    private fun handleGenaSubscribe(req: HttpRequest): ByteArray {
        if (!isSupportedEventPath(req.path)) {
            return buildHttpResponse(404, "Not Found", "text/plain; charset=utf-8", "Not Found")
        }
        val sidHeader = req.headers["sid"]?.trim()?.takeIf { it.isNotEmpty() }
        val hasCallback = req.headers.containsKey("callback")
        val hasNt = req.headers.containsKey("nt")
        if (sidHeader != null && (hasCallback || hasNt)) {
            return buildHttpResponse(400, "Bad Request", null, "")
        }
        val timeoutSec = parseGenaTimeoutSec(req.headers["timeout"])
        val now = clockMs()

        if (sidHeader != null) {
            val renewed = synchronized(stateLock) {
                val sub = subscriptions[sidHeader]
                if (sub == null || sub.servicePath != req.path || now >= sub.expiresAtMs) {
                    if (sub != null && now >= sub.expiresAtMs) {
                        subscriptions.remove(sidHeader)
                    }
                    false
                } else {
                    sub.expiresAtMs = now + timeoutSec * 1_000L
                    if (isSubscriptionOwnedByActiveSessionLocked(sub)) {
                        lastOwnerActivityAtMs = now
                        if (req.path == EVENT_AVTRANSPORT_PATH) {
                            ownerUnsubscribedAtMs = 0L
                        }
                    }
                    true
                }
            }
            if (!renewed) {
                return buildHttpResponse(412, "Precondition Failed", null, "")
            }
            return buildHttpResponse(
                statusCode = 200,
                reason = "OK",
                contentType = null,
                body = "",
                extraHeaders = mapOf(
                    "SID" to sidHeader,
                    "TIMEOUT" to "Second-$timeoutSec",
                ),
            )
        }

        val ntHeader = req.headers["nt"]?.trim()
        if (ntHeader != null && !ntHeader.equals("upnp:event", ignoreCase = true)) {
            return buildHttpResponse(412, "Precondition Failed", null, "")
        }
        val callbackHeader = req.headers["callback"]
        val callbackUrls = if (callbackHeader != null) {
            validateSafeGenaCallbackUrls(callbackHeader, req.remoteIp)
                ?: return buildHttpResponse(412, "Precondition Failed", null, "")
        } else {
            emptyList()
        }

        val newSid = "uuid:${UUID.randomUUID()}"
        val reqIdentity = resolveDlnaControllerIdentity(req.remoteIp, req.headers)
        synchronized(stateLock) {
            pruneExpiredSubscriptionsLocked(now)
            val isOwner = activeOwnedDlnaSessionForControlLocked(req) != null
            val sub = GenaSubscription(
                sid = newSid,
                servicePath = req.path,
                controllerIdentity = reqIdentity,
                callbackUrls = callbackUrls,
                expiresAtMs = now + timeoutSec * 1_000L,
                seq = 0L,
                boundSessionId = if (isOwner) ownedSessionId else null,
            )
            subscriptions[newSid] = sub
            if (isOwner) {
                lastOwnerActivityAtMs = now
                if (req.path == EVENT_AVTRANSPORT_PATH) {
                    ownerUnsubscribedAtMs = 0L
                }
            }
            if (callbackUrls.isNotEmpty()) {
                enqueueSingleSubscriptionNotifyLocked(sub)
            }
        }
        return buildHttpResponse(
            statusCode = 200,
            reason = "OK",
            contentType = null,
            body = "",
            extraHeaders = mapOf(
                "SID" to newSid,
                "TIMEOUT" to "Second-$timeoutSec",
            ),
        )
    }

    private fun handleGenaUnsubscribe(req: HttpRequest): ByteArray {
        if (!isSupportedEventPath(req.path)) {
            return buildHttpResponse(404, "Not Found", "text/plain; charset=utf-8", "Not Found")
        }
        if (req.headers.containsKey("callback") || req.headers.containsKey("nt")) {
            return buildHttpResponse(400, "Bad Request", null, "")
        }
        val sid = req.headers["sid"]?.trim()?.takeIf { it.isNotEmpty() }
            ?: return buildHttpResponse(412, "Precondition Failed", null, "")

        val removed = synchronized(stateLock) {
            val now = clockMs()
            val sub = subscriptions[sid]
            if (sub == null || sub.servicePath != req.path || now >= sub.expiresAtMs) {
                if (sub != null && now >= sub.expiresAtMs) {
                    subscriptions.remove(sid)
                }
                false
            } else {
                subscriptions.remove(sid)
                pruneExpiredSubscriptionsLocked(now)
                if (req.path == EVENT_AVTRANSPORT_PATH && isSubscriptionOwnedByActiveSessionLocked(sub)) {
                    val hasOtherOwnerSub = subscriptions.values.any { other ->
                        other.servicePath == EVENT_AVTRANSPORT_PATH &&
                            now < other.expiresAtMs &&
                            isSubscriptionOwnedByActiveSessionLocked(other)
                    }
                    if (!hasOtherOwnerSub) {
                        ownerUnsubscribedAtMs = now
                        lastOwnerActivityAtMs = now
                    }
                }
                true
            }
        }
        return if (removed) {
            buildHttpResponse(200, "OK", null, "")
        } else {
            buildHttpResponse(412, "Precondition Failed", null, "")
        }
    }

    private fun buildGenaEventBodyLocked(
        servicePath: String,
        includeMediaUri: Boolean = false,
    ): String = when (servicePath) {
        EVENT_AVTRANSPORT_PATH -> {
            val exposedUri = if (includeMediaUri) currentUri else ""
            val lastChange = """<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/"><InstanceID val="0"><TransportState val="$transportState"/><TransportStatus val="OK"/><CurrentTrackURI val="${xmlEscape(exposedUri)}"/><AVTransportURI val="${xmlEscape(exposedUri)}"/><CurrentTrackDuration val="${formatDlnaTime(durationMs)}"/><CurrentMediaDuration val="${formatDlnaTime(durationMs)}"/></InstanceID></Event>"""
            """<?xml version="1.0" encoding="utf-8"?>
<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">
  <e:property>
    <LastChange>${xmlEscape(lastChange)}</LastChange>
  </e:property>
</e:propertyset>
"""
        }
        EVENT_RENDERINGCONTROL_PATH -> {
            val lastChange = """<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/"><InstanceID val="0"><Volume channel="Master" val="$volumePercent"/><Mute channel="Master" val="${if (muted) "1" else "0"}"/></InstanceID></Event>"""
            """<?xml version="1.0" encoding="utf-8"?>
<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">
  <e:property>
    <LastChange>${xmlEscape(lastChange)}</LastChange>
  </e:property>
</e:propertyset>
"""
        }
        else -> {
            """<?xml version="1.0" encoding="utf-8"?>
<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">
  <e:property><SourceProtocolInfo></SourceProtocolInfo></e:property>
  <e:property><SinkProtocolInfo>${xmlEscape(SINK_PROTOCOL_INFO)}</SinkProtocolInfo></e:property>
  <e:property><CurrentConnectionIDs>0</CurrentConnectionIDs></e:property>
</e:propertyset>
"""
        }
    }

    private fun enqueueSingleSubscriptionNotifyLocked(sub: GenaSubscription) {
        val executor = genaExecutor
        if (executor == null || executor.isShutdown || sub.callbackUrls.isEmpty()) return
        val seq = sub.seq
        sub.seq = if (seq >= 4_294_967_295L) 1L else seq + 1L
        val includeMediaUri = isSubscriptionOwnedByActiveSessionLocked(sub)
        val task = GenaNotifyTask(
            sid = sub.sid,
            seq = seq,
            callbackUrls = sub.callbackUrls,
            bodyXml = buildGenaEventBodyLocked(sub.servicePath, includeMediaUri = includeMediaUri),
        )
        runCatching { executor.execute { sendGenaNotify(task) } }
    }

    private fun enqueueServiceNotifyLocked(servicePath: String) {
        val executor = genaExecutor
        if (executor == null || executor.isShutdown || subscriptions.isEmpty()) return
        val now = clockMs()
        pruneExpiredSubscriptionsLocked(now)
        val targets = subscriptions.values.filter { it.servicePath == servicePath && it.callbackUrls.isNotEmpty() }
        if (targets.isEmpty()) return
        for (sub in targets) {
            val includeMediaUri = isSubscriptionOwnedByActiveSessionLocked(sub)
            val bodyXml = buildGenaEventBodyLocked(servicePath, includeMediaUri = includeMediaUri)
            val seq = sub.seq
            sub.seq = if (seq >= 4_294_967_295L) 1L else seq + 1L
            val task = GenaNotifyTask(
                sid = sub.sid,
                seq = seq,
                callbackUrls = sub.callbackUrls,
                bodyXml = bodyXml,
            )
            runCatching { executor.execute { sendGenaNotify(task) } }
        }
    }

    private fun sendGenaNotify(task: GenaNotifyTask) {
        if (!running.get()) return
        val bodyBytes = task.bodyXml.toByteArray(StandardCharsets.UTF_8)
        for (uri in task.callbackUrls) {
            val rawHost = uri.host ?: continue
            val resolvedAddr = parseLiteralIpAddress(rawHost) ?: continue
            if (!isAllowedLanOrLoopbackAddress(resolvedAddr)) continue
            val port = if (uri.port == -1) 80 else uri.port
            if (port !in 1..65535) continue
            val rawPath = uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
            val target = if (!uri.rawQuery.isNullOrEmpty()) "$rawPath?${uri.rawQuery}" else rawPath
            val hostHeader = if (uri.port > 0) "$rawHost:$port" else rawHost
            val delivered = runCatching {
                Socket().use { sock ->
                    sock.connect(InetSocketAddress(resolvedAddr, port), GENA_SOCKET_TIMEOUT_MS)
                    sock.soTimeout = GENA_SOCKET_TIMEOUT_MS
                    val headerText = buildString {
                        append("NOTIFY ").append(target).append(" HTTP/1.1\r\n")
                        append("Host: ").append(hostHeader).append("\r\n")
                        append("Content-Type: ").append(XML_CONTENT_TYPE).append("\r\n")
                        append("Content-Length: ").append(bodyBytes.size).append("\r\n")
                        append("NT: upnp:event\r\n")
                        append("NTS: upnp:propchange\r\n")
                        append("SID: ").append(task.sid).append("\r\n")
                        append("SEQ: ").append(task.seq).append("\r\n")
                        append("Connection: close\r\n")
                        append("\r\n")
                    }
                    val out = sock.getOutputStream()
                    out.write(headerText.toByteArray(StandardCharsets.ISO_8859_1))
                    out.write(bodyBytes)
                    out.flush()
                    val statusLine = readLineCrlf(BufferedInputStream(sock.getInputStream())).orEmpty()
                    statusLine.contains(" 2") || statusLine.isNotEmpty()
                }
            }.getOrDefault(false)
            if (delivered) return
        }
    }

    private fun isSameControllerLocked(req: HttpRequest): Boolean {
        val ownedId = ownedControllerIdentity ?: return false
        val reqId = resolveDlnaControllerIdentity(req.remoteIp, req.headers) ?: return false
        return reqId == ownedId
    }

    private fun activeOwnedDlnaSessionForControlLocked(req: HttpRequest): String? {
        val sid = ownedSessionId ?: return null
        val snap = coordinator.state.value
        if (snap.state != CastState.CASTING_AP_VIDEO || snap.activeMode != "dlna_video" || snap.sessionId != sid) {
            return null
        }
        return if (isSameControllerLocked(req)) sid else null
    }

    private fun activeOwnedDlnaTargetForControlLocked(req: HttpRequest): Pair<String, Long>? {
        val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return null
        return sid to ownedPlaybackEpoch
    }

    private fun touchOwnerActivityIfActiveLocked(req: HttpRequest, now: Long = clockMs()) {
        if (activeOwnedDlnaSessionForControlLocked(req) != null) {
            lastOwnerActivityAtMs = now
        }
    }

    private fun handleAvTransportControl(req: HttpRequest): ByteArray {
        val action = extractSoapAction(req.headers, req.body)
        return when (action.lowercase(Locale.US)) {
            "setavtransporturi" -> {
                if (coordinator.currentRequiredPin() != null) {
                    return buildSoapFaultResponse(701, "Transition not available (PIN required)")
                }
                val rawUri = extractXmlTagValue(req.body, "CurrentURI").orEmpty()
                val mediaUrl = xmlUnescape(rawUri).trim()
                if (mediaUrl.isBlank() || mediaUrl.equals("null", ignoreCase = true)) {
                    if (!coordinator.state.value.isBusy) {
                        return buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "SetAVTransportURI", "")
                    }
                    val target = synchronized(stateLock) { activeOwnedDlnaTargetForControlLocked(req) }
                    return if (target != null) {
                        stopOwnedDlnaSession(target.first, target.second, "dlna_clear_uri")
                        buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "SetAVTransportURI", "")
                    } else {
                        buildSoapFaultResponse(701, "Transition not available")
                    }
                }
                val rawMeta = extractXmlTagValue(req.body, "CurrentURIMetaData").orEmpty()
                val metaData = xmlUnescape(rawMeta)
                val deviceName = resolveClientDeviceName(req.headers)
                val reqIdentity = resolveDlnaControllerIdentity(req.remoteIp, req.headers)
                val existingId = synchronized(stateLock) {
                    if (reqIdentity != null && activeOwnedDlnaSessionForControlLocked(req) != null) {
                        ownedSessionId
                    } else {
                        null
                    }
                }

                when (val admission = coordinator.requestDlnaVideo(deviceName, mediaUrl, existingSessionId = existingId)) {
                    is SessionAdmission.Admitted -> {
                        synchronized(stateLock) {
                            val currentSnap = coordinator.state.value
                            if (
                                currentSnap.sessionId == admission.sessionId &&
                                currentSnap.mediaGeneration == admission.mediaGeneration
                            ) {
                                val now = clockMs()
                                ownedSessionId = admission.sessionId
                                ownedMediaGeneration = admission.mediaGeneration
                                ownedPlaybackEpoch += 1L
                                ownedControllerIdentity = reqIdentity
                                activeControllerIp = req.remoteIp.trim().takeIf { it.isNotBlank() }
                                activeControllerPlatform = inferDlnaPlatformFromHeaders(req.headers)
                                currentUri = mediaUrl
                                currentUriMetaData = metaData
                                transportState = "TRANSITIONING"
                                positionMs = 0L
                                durationMs = 0L
                                lastOwnerActivityAtMs = now
                                pausedByRemoteClient = false
                                pausedByRemoteAtMs = 0L
                                ownerUnsubscribedAtMs = 0L
                                pruneExpiredSubscriptionsLocked(now)
                                if (reqIdentity != null) {
                                    for (sub in subscriptions.values) {
                                        if (sub.boundSessionId == null && sub.controllerIdentity == reqIdentity) {
                                            sub.boundSessionId = admission.sessionId
                                        }
                                    }
                                }
                                enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
                            }
                        }
                        buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "SetAVTransportURI", "")
                    }
                    is SessionAdmission.Rejected, is SessionAdmission.PinChallenge -> {
                        buildSoapFaultResponse(701, "Transition not available")
                    }
                }
            }

            "play" -> {
                val validSessionId = synchronized(stateLock) {
                    val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return@synchronized null
                    transportState = "PLAYING"
                    lastOwnerActivityAtMs = clockMs()
                    pausedByRemoteClient = false
                    pausedByRemoteAtMs = 0L
                    ownerUnsubscribedAtMs = 0L
                    enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
                    sid
                } ?: return buildSoapFaultResponse(701, "Transition not available")
                _remoteCommands.tryEmit(DlnaRemoteCommand.SetRate(1.0f, sessionId = validSessionId))
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "Play", "")
            }

            "pause" -> {
                val validSessionId = synchronized(stateLock) {
                    val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return@synchronized null
                    val now = clockMs()
                    transportState = "PAUSED_PLAYBACK"
                    lastOwnerActivityAtMs = now
                    pausedByRemoteClient = true
                    pausedByRemoteAtMs = now
                    enqueueServiceNotifyLocked(EVENT_AVTRANSPORT_PATH)
                    sid
                } ?: return buildSoapFaultResponse(701, "Transition not available")
                _remoteCommands.tryEmit(DlnaRemoteCommand.SetRate(0.0f, sessionId = validSessionId))
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "Pause", "")
            }

            "stop" -> {
                val target = synchronized(stateLock) { activeOwnedDlnaTargetForControlLocked(req) }
                if (target == null) {
                    return if (!coordinator.state.value.isBusy) {
                        buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "Stop", "")
                    } else {
                        buildSoapFaultResponse(701, "Transition not available")
                    }
                }
                stopOwnedDlnaSession(target.first, target.second, "dlna_stop")
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "Stop", "")
            }

            "seek" -> {
                val targetRaw = xmlUnescape(extractXmlTagValue(req.body, "Target").orEmpty()).trim()
                val targetMs = parseDlnaTimeToMs(targetRaw)
                    ?: return buildSoapFaultResponse(711, "Illegal seek target")
                val validSessionId = synchronized(stateLock) {
                    val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return@synchronized null
                    positionMs = targetMs
                    lastOwnerActivityAtMs = clockMs()
                    pausedByRemoteClient = false
                    pausedByRemoteAtMs = 0L
                    ownerUnsubscribedAtMs = 0L
                    sid
                } ?: return buildSoapFaultResponse(701, "Transition not available")
                _remoteCommands.tryEmit(DlnaRemoteCommand.Scrub(targetMs, sessionId = validSessionId))
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "Seek", "")
            }

            "getpositioninfo" -> {
                val (uri, meta, pos, dur) = synchronized(stateLock) {
                    touchOwnerActivityIfActiveLocked(req)
                    Quad(currentUri, currentUriMetaData, positionMs, durationMs)
                }
                val durStr = formatDlnaTime(dur)
                val posStr = formatDlnaTime(pos)
                val payload = """
                    <Track>${if (uri.isNotBlank()) 1 else 0}</Track>
                    <TrackDuration>$durStr</TrackDuration>
                    <TrackMetaData>${xmlEscape(meta)}</TrackMetaData>
                    <TrackURI>${xmlEscape(uri)}</TrackURI>
                    <RelTime>$posStr</RelTime>
                    <AbsTime>$posStr</AbsTime>
                    <RelCount>2147483647</RelCount>
                    <AbsCount>2147483647</AbsCount>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetPositionInfo", payload)
            }

            "gettransportinfo" -> {
                val state = synchronized(stateLock) {
                    touchOwnerActivityIfActiveLocked(req)
                    transportState
                }
                val payload = """
                    <CurrentTransportState>$state</CurrentTransportState>
                    <CurrentTransportStatus>OK</CurrentTransportStatus>
                    <CurrentSpeed>1</CurrentSpeed>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetTransportInfo", payload)
            }

            "getmediainfo" -> {
                val (uri, meta, _, dur) = synchronized(stateLock) {
                    touchOwnerActivityIfActiveLocked(req)
                    Quad(currentUri, currentUriMetaData, positionMs, durationMs)
                }
                val payload = """
                    <NrTracks>${if (uri.isNotBlank()) 1 else 0}</NrTracks>
                    <MediaDuration>${formatDlnaTime(dur)}</MediaDuration>
                    <CurrentURI>${xmlEscape(uri)}</CurrentURI>
                    <CurrentURIMetaData>${xmlEscape(meta)}</CurrentURIMetaData>
                    <NextURI></NextURI>
                    <NextURIMetaData></NextURIMetaData>
                    <PlayMedium>NETWORK</PlayMedium>
                    <RecordMedium>NOT_IMPLEMENTED</RecordMedium>
                    <WriteStatus>NOT_IMPLEMENTED</WriteStatus>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetMediaInfo", payload)
            }

            "getdevicecapabilities" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                val payload = """
                    <PlayMedia>NETWORK</PlayMedia>
                    <RecMedia>NOT_IMPLEMENTED</RecMedia>
                    <RecQualityModes>NOT_IMPLEMENTED</RecQualityModes>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetDeviceCapabilities", payload)
            }

            "gettransportsettings" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                val payload = """
                    <PlayMode>NORMAL</PlayMode>
                    <RecQualityMode>NOT_IMPLEMENTED</RecQualityMode>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetTransportSettings", payload)
            }

            "getcurrenttransportactions" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                val payload = "<Actions>Play,Stop,Pause,Seek</Actions>"
                buildSoapSuccessResponse(SERVICE_TYPE_AVTRANSPORT, "GetCurrentTransportActions", payload)
            }

            else -> buildSoapFaultResponse(401, "Invalid Action: $action")
        }
    }

    private fun handleRenderingControl(req: HttpRequest): ByteArray {
        val action = extractSoapAction(req.headers, req.body)
        return when (action.lowercase(Locale.US)) {
            "getvolume" -> {
                val vol = synchronized(stateLock) {
                    touchOwnerActivityIfActiveLocked(req)
                    volumePercent
                }
                buildSoapSuccessResponse(SERVICE_TYPE_RENDERINGCONTROL, "GetVolume", "<CurrentVolume>$vol</CurrentVolume>")
            }

            "setvolume" -> {
                val raw = extractXmlTagValue(req.body, "DesiredVolume")?.trim()?.toIntOrNull()
                    ?: return buildSoapFaultResponse(402, "Invalid Args: DesiredVolume")
                val clamped = raw.coerceIn(0, 100)
                val validSessionId = synchronized(stateLock) {
                    val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return@synchronized null
                    volumePercent = clamped
                    lastOwnerActivityAtMs = clockMs()
                    enqueueServiceNotifyLocked(EVENT_RENDERINGCONTROL_PATH)
                    sid
                } ?: return buildSoapFaultResponse(701, "Transition not available")
                _remoteCommands.tryEmit(DlnaRemoteCommand.SetVolume(clamped, sessionId = validSessionId))
                buildSoapSuccessResponse(SERVICE_TYPE_RENDERINGCONTROL, "SetVolume", "")
            }

            "getmute" -> {
                val isMuted = synchronized(stateLock) {
                    touchOwnerActivityIfActiveLocked(req)
                    muted
                }
                buildSoapSuccessResponse(
                    SERVICE_TYPE_RENDERINGCONTROL,
                    "GetMute",
                    "<CurrentMute>${if (isMuted) "1" else "0"}</CurrentMute>",
                )
            }

            "setmute" -> {
                val raw = extractXmlTagValue(req.body, "DesiredMute")?.trim()
                    ?: return buildSoapFaultResponse(402, "Invalid Args: DesiredMute")
                val nextMuted = raw == "1" || raw.equals("true", ignoreCase = true)
                val validSessionId = synchronized(stateLock) {
                    val sid = activeOwnedDlnaSessionForControlLocked(req) ?: return@synchronized null
                    muted = nextMuted
                    lastOwnerActivityAtMs = clockMs()
                    enqueueServiceNotifyLocked(EVENT_RENDERINGCONTROL_PATH)
                    sid
                } ?: return buildSoapFaultResponse(701, "Transition not available")
                _remoteCommands.tryEmit(DlnaRemoteCommand.SetMuted(nextMuted, sessionId = validSessionId))
                buildSoapSuccessResponse(SERVICE_TYPE_RENDERINGCONTROL, "SetMute", "")
            }

            else -> buildSoapFaultResponse(401, "Invalid Action: $action")
        }
    }

    private fun handleConnectionManagerControl(req: HttpRequest): ByteArray {
        val action = extractSoapAction(req.headers, req.body)
        return when (action.lowercase(Locale.US)) {
            "getprotocolinfo" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                val payload = """
                    <Source></Source>
                    <Sink>${xmlEscape(SINK_PROTOCOL_INFO)}</Sink>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_CONNECTIONMANAGER, "GetProtocolInfo", payload)
            }

            "getcurrentconnectionids" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                buildSoapSuccessResponse(
                    SERVICE_TYPE_CONNECTIONMANAGER,
                    "GetCurrentConnectionIDs",
                    "<ConnectionIDs>0</ConnectionIDs>",
                )
            }

            "getcurrentconnectioninfo" -> {
                synchronized(stateLock) { touchOwnerActivityIfActiveLocked(req) }
                val payload = """
                    <RcsID>0</RcsID>
                    <AVTransportID>0</AVTransportID>
                    <ProtocolInfo></ProtocolInfo>
                    <PeerConnectionManager></PeerConnectionManager>
                    <PeerConnectionID>-1</PeerConnectionID>
                    <Direction>Input</Direction>
                    <Status>OK</Status>
                """.trimIndent()
                buildSoapSuccessResponse(SERVICE_TYPE_CONNECTIONMANAGER, "GetCurrentConnectionInfo", payload)
            }

            else -> buildSoapFaultResponse(401, "Invalid Action: $action")
        }
    }

    // --- SSDP Discovery ---

    private fun startSsdp() {
        val multicastAddr = InetAddress.getByName(SSDP_MULTICAST_HOST)
        val groupSocketAddr = InetSocketAddress(multicastAddr, SSDP_PORT)

        val boundMulticast = runCatching {
            MulticastSocket(null).apply {
                reuseAddress = true
                bind(InetSocketAddress(SSDP_PORT))
                timeToLive = 4
                soTimeout = 1_000
                var joinedAny = false
                val ifaces = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }.getOrNull().orEmpty()
                for (iface in ifaces) {
                    if (!iface.isUp || iface.isLoopback || !iface.supportsMulticast()) continue
                    val hasIpv4 = iface.inetAddresses.toList().any { it is Inet4Address && !it.isLoopbackAddress }
                    if (!hasIpv4) continue
                    val joined = runCatching {
                        joinGroup(groupSocketAddr, iface)
                        true
                    }.getOrElse { false }
                    if (joined) joinedAny = true
                }
                if (!joinedAny) {
                    @Suppress("DEPRECATION")
                    runCatching { joinGroup(multicastAddr) }
                }
            }
        }.onFailure { e ->
            logWarn("Unable to bind SSDP port $SSDP_PORT (${e.message}); falling back to periodic NOTIFY ssdp:alive")
        }.getOrNull()

        if (boundMulticast != null) {
            ssdpMulticastSocket = boundMulticast
            ssdpBound = true
            ssdpListenThread = Thread(::ssdpListenLoop, "qs-dlna-ssdp-listen").apply {
                isDaemon = true
                start()
            }
        } else {
            ssdpBound = false
            ssdpFallbackSocket = runCatching { DatagramSocket() }.getOrNull()
        }

        ssdpAnnounceThread = Thread(::ssdpAnnounceLoop, "qs-dlna-ssdp-announce").apply {
            isDaemon = true
            start()
        }
    }

    private fun ssdpListenLoop() {
        val sock = ssdpMulticastSocket ?: return
        val buf = ByteArray(4096)
        while (running.get() && !sock.isClosed) {
            try {
                val packet = DatagramPacket(buf, buf.size)
                sock.receive(packet)
                val msg = String(packet.data, packet.offset, packet.length, StandardCharsets.UTF_8)
                handleSsdpPacket(sock, msg, packet.address, packet.port)
            } catch (_: SocketTimeoutException) {
                // Normal poll wakeup
            } catch (_: SocketException) {
                if (!running.get()) break
            } catch (e: Exception) {
                if (running.get()) {
                    logWarn("SSDP receive error: ${e.message}")
                }
            }
        }
    }

    private fun ssdpAnnounceLoop() {
        // Immediate 3-burst on startup
        if (!isDiscoverySuppressed()) {
            sendSsdpAliveBurst(burstCount = 3, spacingMs = 150L)
        }
        while (running.get()) {
            val sleepMs = if (ssdpBound) SSDP_ALIVE_INTERVAL_BOUND_MS else SSDP_ALIVE_INTERVAL_FALLBACK_MS
            try {
                Thread.sleep(sleepMs)
            } catch (_: InterruptedException) {
                if (!running.get()) break
            }
            if (!running.get()) break
            if (!isDiscoverySuppressed()) {
                sendSsdpAliveBurst(burstCount = 1, spacingMs = 0L)
            }
        }
    }

    private fun handleSsdpPacket(
        socket: MulticastSocket,
        message: String,
        remoteAddr: InetAddress,
        remotePort: Int,
    ) {
        if (!message.startsWith("M-SEARCH", ignoreCase = true)) return
        if (isDiscoverySuppressed()) return
        val lanIp = validLanIpOrNull() ?: return
        val port = actualHttpPort
        if (port <= 0) return

        val headers = parseSsdpHeaders(message)
        val st = headers["st"]?.trim() ?: return
        val currentUdn = udn
        val location = "http://$lanIp:$port$DEVICE_XML_PATH"
        val targets = matchingSearchTargets(st, currentUdn)
        if (targets.isEmpty()) return

        val dateHeader = formatHttpDate()
        val currentBootId = bootId.get()
        for ((respSt, respUsn) in targets) {
            val response = buildString {
                append("HTTP/1.1 200 OK\r\n")
                append("CACHE-CONTROL: max-age=1800\r\n")
                append("DATE: ").append(dateHeader).append("\r\n")
                append("EXT:\r\n")
                append("LOCATION: ").append(location).append("\r\n")
                append("OPT: \"http://schemas.upnp.org/upnp/1/0/\"; ns=01\r\n")
                append("SERVER: ").append(SERVER_HEADER).append("\r\n")
                append("ST: ").append(respSt).append("\r\n")
                append("USN: ").append(respUsn).append("\r\n")
                append("BOOTID.UPNP.ORG: ").append(currentBootId).append("\r\n")
                append("CONFIGID.UPNP.ORG: 1\r\n")
                append("\r\n")
            }
            val bytes = response.toByteArray(StandardCharsets.UTF_8)
            runCatching {
                socket.send(DatagramPacket(bytes, bytes.size, remoteAddr, remotePort))
            }
        }
    }

    private fun sendSsdpAliveBurst(burstCount: Int, spacingMs: Long) {
        val lanIp = validLanIpOrNull() ?: return
        val port = actualHttpPort
        if (port <= 0) return
        val sock: DatagramSocket = ssdpMulticastSocket ?: ssdpFallbackSocket ?: return
        val multicastAddr = runCatching { InetAddress.getByName(SSDP_MULTICAST_HOST) }.getOrNull() ?: return

        val currentUdn = udn
        val location = "http://$lanIp:$port$DEVICE_XML_PATH"
        val currentBootId = bootId.get()
        val entries = ssdpAdvertisementEntries(currentUdn)

        repeat(burstCount) { burstIdx ->
            if (!running.get() || isDiscoverySuppressed()) return
            for ((nt, usn) in entries) {
                val msg = buildString {
                    append("NOTIFY * HTTP/1.1\r\n")
                    append("HOST: ").append(SSDP_MULTICAST_HOST).append(":").append(SSDP_PORT).append("\r\n")
                    append("CACHE-CONTROL: max-age=1800\r\n")
                    append("LOCATION: ").append(location).append("\r\n")
                    append("NT: ").append(nt).append("\r\n")
                    append("NTS: ssdp:alive\r\n")
                    append("SERVER: ").append(SERVER_HEADER).append("\r\n")
                    append("USN: ").append(usn).append("\r\n")
                    append("BOOTID.UPNP.ORG: ").append(currentBootId).append("\r\n")
                    append("CONFIGID.UPNP.ORG: 1\r\n")
                    append("\r\n")
                }
                val bytes = msg.toByteArray(StandardCharsets.UTF_8)
                runCatching { sock.send(DatagramPacket(bytes, bytes.size, multicastAddr, SSDP_PORT)) }
            }
            if (burstIdx + 1 < burstCount && spacingMs > 0L) {
                runCatching { Thread.sleep(spacingMs) }
            }
        }
    }

    private fun sendSsdpByeBye() {
        val sock: DatagramSocket = ssdpMulticastSocket ?: ssdpFallbackSocket ?: return
        if (sock.isClosed) return
        val multicastAddr = runCatching { InetAddress.getByName(SSDP_MULTICAST_HOST) }.getOrNull() ?: return
        val currentBootId = bootId.get()
        for ((nt, usn) in ssdpAdvertisementEntries(udn)) {
            val msg = buildString {
                append("NOTIFY * HTTP/1.1\r\n")
                append("HOST: ").append(SSDP_MULTICAST_HOST).append(":").append(SSDP_PORT).append("\r\n")
                append("NT: ").append(nt).append("\r\n")
                append("NTS: ssdp:byebye\r\n")
                append("USN: ").append(usn).append("\r\n")
                append("BOOTID.UPNP.ORG: ").append(currentBootId).append("\r\n")
                append("CONFIGID.UPNP.ORG: 1\r\n")
                append("\r\n")
            }
            val bytes = msg.toByteArray(StandardCharsets.UTF_8)
            runCatching { sock.send(DatagramPacket(bytes, bytes.size, multicastAddr, SSDP_PORT)) }
        }
    }

    private fun isDiscoverySuppressed(): Boolean {
        if (coordinator.currentRequiredPin() != null) return true
        return validLanIpOrNull() == null
    }

    private fun validLanIpOrNull(): String? {
        val ip = lanIpProvider().trim()
        if (ip.isBlank() || ip == "localhost" || ip.startsWith("127.") || ip == "::1") return null
        return ip
    }

    private fun ssdpAdvertisementEntries(currentUdn: String): List<Pair<String, String>> = listOf(
        "upnp:rootdevice" to "$currentUdn::upnp:rootdevice",
        currentUdn to currentUdn,
        DEVICE_TYPE_MEDIARENDERER to "$currentUdn::$DEVICE_TYPE_MEDIARENDERER",
        SERVICE_TYPE_AVTRANSPORT to "$currentUdn::$SERVICE_TYPE_AVTRANSPORT",
        SERVICE_TYPE_RENDERINGCONTROL to "$currentUdn::$SERVICE_TYPE_RENDERINGCONTROL",
        SERVICE_TYPE_CONNECTIONMANAGER to "$currentUdn::$SERVICE_TYPE_CONNECTIONMANAGER",
    )

    private fun matchingSearchTargets(st: String, currentUdn: String): List<Pair<String, String>> {
        val all = ssdpAdvertisementEntries(currentUdn)
        if (st.equals("ssdp:all", ignoreCase = true)) return all
        return all.filter { (nt, _) -> nt.equals(st, ignoreCase = true) }
    }

    private fun parseSsdpHeaders(message: String): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        for (line in message.split("\r\n", "\n").drop(1)) {
            val colon = line.indexOf(':')
            if (colon > 0) {
                out[line.substring(0, colon).trim().lowercase(Locale.US)] = line.substring(colon + 1).trim()
            }
        }
        return out
    }

    private fun buildDeviceDescriptionXml(): String {
        val friendlyName = broadcastNameProvider().trim().ifBlank { "QuickScreen TV" }
        return """<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">
  <specVersion>
    <major>1</major>
    <minor>0</minor>
  </specVersion>
  <device>
    <deviceType>$DEVICE_TYPE_MEDIARENDERER</deviceType>
    <friendlyName>${xmlEscape(friendlyName)}</friendlyName>
    <manufacturer>QuickScreen</manufacturer>
    <manufacturerURL>https://quickscreen.local</manufacturerURL>
    <modelDescription>QuickScreen TV DLNA MediaRenderer</modelDescription>
    <modelName>QuickScreen TV</modelName>
    <modelNumber>1.0.0</modelNumber>
    <UDN>$udn</UDN>
    <dlna:X_DLNADOC xmlns:dlna="urn:schemas-dlna-org:device-1-0">DMR-1.50</dlna:X_DLNADOC>
    <serviceList>
      <service>
        <serviceType>$SERVICE_TYPE_AVTRANSPORT</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <SCPDURL>$SCPD_AVTRANSPORT_PATH</SCPDURL>
        <controlURL>$CONTROL_AVTRANSPORT_PATH</controlURL>
        <eventSubURL>$EVENT_AVTRANSPORT_PATH</eventSubURL>
      </service>
      <service>
        <serviceType>$SERVICE_TYPE_RENDERINGCONTROL</serviceType>
        <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
        <SCPDURL>$SCPD_RENDERINGCONTROL_PATH</SCPDURL>
        <controlURL>$CONTROL_RENDERINGCONTROL_PATH</controlURL>
        <eventSubURL>$EVENT_RENDERINGCONTROL_PATH</eventSubURL>
      </service>
      <service>
        <serviceType>$SERVICE_TYPE_CONNECTIONMANAGER</serviceType>
        <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
        <SCPDURL>$SCPD_CONNECTIONMANAGER_PATH</SCPDURL>
        <controlURL>$CONTROL_CONNECTIONMANAGER_PATH</controlURL>
        <eventSubURL>$EVENT_CONNECTIONMANAGER_PATH</eventSubURL>
      </service>
    </serviceList>
  </device>
</root>
"""
    }

    private fun buildSoapSuccessResponse(serviceType: String, actionName: String, innerXml: String): ByteArray {
        val body = """<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:${actionName}Response xmlns:u="$serviceType">
      $innerXml
    </u:${actionName}Response>
  </s:Body>
</s:Envelope>
"""
        return buildHttpResponse(200, "OK", XML_CONTENT_TYPE, body, mapOf("EXT" to ""))
    }

    private fun buildSoapFaultResponse(errorCode: Int, errorDescription: String): ByteArray {
        val body = """<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <s:Fault>
      <faultcode>s:Client</faultcode>
      <faultstring>UPnPError</faultstring>
      <detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0">
          <errorCode>$errorCode</errorCode>
          <errorDescription>${xmlEscape(errorDescription)}</errorDescription>
        </UPnPError>
      </detail>
    </s:Fault>
  </s:Body>
</s:Envelope>
"""
        return buildHttpResponse(500, "Internal Server Error", XML_CONTENT_TYPE, body, mapOf("EXT" to ""))
    }

    private fun buildHttpResponse(
        statusCode: Int,
        reason: String,
        contentType: String?,
        body: String,
        extraHeaders: Map<String, String> = emptyMap(),
    ): ByteArray {
        val bodyBytes = body.toByteArray(StandardCharsets.UTF_8)
        val headersText = buildString {
            append("HTTP/1.1 ").append(statusCode).append(' ').append(reason).append("\r\n")
            if (contentType != null) {
                append("Content-Type: ").append(contentType).append("\r\n")
            }
            append("Content-Length: ").append(bodyBytes.size).append("\r\n")
            append("SERVER: ").append(SERVER_HEADER).append("\r\n")
            append("DATE: ").append(formatHttpDate()).append("\r\n")
            append("Connection: close\r\n")
            for ((k, v) in extraHeaders) {
                append(k).append(": ").append(v).append("\r\n")
            }
            append("\r\n")
        }
        val headerBytes = headersText.toByteArray(StandardCharsets.ISO_8859_1)
        val combined = ByteArray(headerBytes.size + bodyBytes.size)
        System.arraycopy(headerBytes, 0, combined, 0, headerBytes.size)
        System.arraycopy(bodyBytes, 0, combined, headerBytes.size, bodyBytes.size)
        return combined
    }

    private fun extractSoapAction(headers: Map<String, String>, body: String): String {
        val rawHeader = headers["soapaction"]?.trim()?.trim('"', '\'')
        if (!rawHeader.isNullOrBlank()) {
            val hashIdx = rawHeader.lastIndexOf('#')
            if (hashIdx >= 0 && hashIdx + 1 < rawHeader.length) {
                return rawHeader.substring(hashIdx + 1).trim().trim('"', '\'')
            }
            return rawHeader
        }
        val match = SOAP_BODY_ACTION_REGEX.find(body)
        return match?.groupValues?.getOrNull(1)?.trim().orEmpty()
    }

    private fun resolveClientDeviceName(headers: Map<String, String>): String {
        val ua = headers["user-agent"].orEmpty()
        return when {
            ua.contains("iQIYI", ignoreCase = true) || ua.contains("Qiyi", ignoreCase = true) -> "爱奇艺 App"
            ua.contains("Tencent", ignoreCase = true) || ua.contains("QQLive", ignoreCase = true) -> "腾讯视频 App"
            ua.contains("Bili", ignoreCase = true) -> "哔哩哔哩 App"
            ua.contains("Youku", ignoreCase = true) -> "优酷 App"
            ua.contains("iPhone", ignoreCase = true) || ua.contains("iOS", ignoreCase = true) -> "iPhone (DLNA)"
            ua.contains("iPad", ignoreCase = true) -> "iPad (DLNA)"
            ua.contains("Android", ignoreCase = true) -> "Android (DLNA)"
            else -> "DLNA 设备"
        }
    }

    private fun formatHttpDate(): String {
        val fmt = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss z", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("GMT")
        return fmt.format(Date())
    }

    private data class Quad<A, B, C, D>(val first: A, val second: B, val third: C, val fourth: D)

    companion object {
        const val DEFAULT_HTTP_PORT = 9988
        const val DEFAULT_PAUSED_CLIENT_IDLE_TIMEOUT_MS = 10_000L
        const val DEFAULT_UNSUBSCRIBE_PAUSE_GRACE_MS = 1_500L
        private const val HTTP_PORT_FALLBACK_SPAN = 10
        private const val HTTP_SOCKET_TIMEOUT_MS = 5_000
        private const val GENA_SOCKET_TIMEOUT_MS = 1_500
        private const val MIN_GENA_TIMEOUT_SEC = 60
        private const val MAX_GENA_TIMEOUT_SEC = 7_200
        private const val DEFAULT_GENA_TIMEOUT_SEC = 1_800
        private const val MAX_HEADER_BYTES = 16 * 1024
        private const val MAX_BODY_BYTES = 256 * 1024

        const val SSDP_MULTICAST_HOST = "239.255.255.250"
        const val SSDP_PORT = 1900
        private const val SSDP_ALIVE_INTERVAL_FALLBACK_MS = 4_000L
        private const val SSDP_ALIVE_INTERVAL_BOUND_MS = 25_000L

        const val DEVICE_XML_PATH = "/dlna/device.xml"
        const val SCPD_AVTRANSPORT_PATH = "/dlna/scpd/avtransport.xml"
        const val SCPD_RENDERINGCONTROL_PATH = "/dlna/scpd/renderingcontrol.xml"
        const val SCPD_CONNECTIONMANAGER_PATH = "/dlna/scpd/connectionmanager.xml"
        const val CONTROL_AVTRANSPORT_PATH = "/dlna/control/avtransport"
        const val CONTROL_RENDERINGCONTROL_PATH = "/dlna/control/renderingcontrol"
        const val CONTROL_CONNECTIONMANAGER_PATH = "/dlna/control/connectionmanager"
        const val EVENT_AVTRANSPORT_PATH = "/dlna/event/avtransport"
        const val EVENT_RENDERINGCONTROL_PATH = "/dlna/event/renderingcontrol"
        const val EVENT_CONNECTIONMANAGER_PATH = "/dlna/event/connectionmanager"

        const val DEVICE_TYPE_MEDIARENDERER = "urn:schemas-upnp-org:device:MediaRenderer:1"
        const val SERVICE_TYPE_AVTRANSPORT = "urn:schemas-upnp-org:service:AVTransport:1"
        const val SERVICE_TYPE_RENDERINGCONTROL = "urn:schemas-upnp-org:service:RenderingControl:1"
        const val SERVICE_TYPE_CONNECTIONMANAGER = "urn:schemas-upnp-org:service:ConnectionManager:1"

        private const val XML_CONTENT_TYPE = "text/xml; charset=\"utf-8\""
        private const val SERVER_HEADER = "Linux/5.0 UPnP/1.0 QuickScreen/1.0"
        private const val SINK_PROTOCOL_INFO =
            "http-get:*:video/mp4:*," +
                "http-get:*:application/vnd.apple.mpegurl:*," +
                "http-get:*:application/x-mpegURL:*," +
                "http-get:*:video/mpeg:*," +
                "http-get:*:audio/mpeg:*," +
                "http-get:*:audio/mpegurl:*," +
                "http-get:*:audio/x-mpegurl:*," +
                "http-get:*:video/x-flv:*," +
                "http-get:*:video/flv:*," +
                "http-get:*:video/mp2t:*," +
                "http-get:*:application/dash+xml:*," +
                "http-get:*:*:*"

        private val XML_ENTITY_REGEX = Regex("&(#x[0-9a-fA-F]+|#[0-9]+|amp|lt|gt|quot|apos);")
        private val SOAP_BODY_ACTION_REGEX = Regex(
            "<(?:[A-Za-z0-9_.-]+:)?Body[^>]*>\\s*<(?:[A-Za-z0-9_.-]+:)?([A-Za-z0-9_]+)",
            setOf(RegexOption.DOT_MATCHES_ALL, RegexOption.IGNORE_CASE),
        )

        internal fun computeDeterministicUdn(deviceId: String): String {
            val md = MessageDigest.getInstance("SHA-256")
            val digest = md.digest(deviceId.ifBlank { "quickscreen-tv-default" }.toByteArray(StandardCharsets.UTF_8))
            val suffix = buildString(12) {
                for (i in 0 until 6) {
                    append(String.format(Locale.US, "%02x", digest[i].toInt() and 0xFF))
                }
            }
            return "uuid:51756963-6b53-6372-6565-$suffix"
        }

        internal fun xmlEscape(value: String): String {
            val sb = StringBuilder(value.length + 16)
            for (ch in value) {
                when (ch) {
                    '&' -> sb.append("&amp;")
                    '<' -> sb.append("&lt;")
                    '>' -> sb.append("&gt;")
                    '"' -> sb.append("&quot;")
                    '\'' -> sb.append("&apos;")
                    else -> sb.append(ch)
                }
            }
            return sb.toString()
        }

        internal fun xmlUnescape(value: String): String {
            if (!value.contains('&')) return value
            return XML_ENTITY_REGEX.replace(value) { match ->
                val entity = match.groupValues[1]
                when {
                    entity == "amp" -> "&"
                    entity == "lt" -> "<"
                    entity == "gt" -> ">"
                    entity == "quot" -> "\""
                    entity == "apos" -> "'"
                    entity.startsWith("#x") || entity.startsWith("#X") -> {
                        val cp = entity.substring(2).toIntOrNull(16)
                        if (cp != null && Character.isValidCodePoint(cp)) String(Character.toChars(cp)) else match.value
                    }
                    entity.startsWith("#") -> {
                        val cp = entity.substring(1).toIntOrNull(10)
                        if (cp != null && Character.isValidCodePoint(cp)) String(Character.toChars(cp)) else match.value
                    }
                    else -> match.value
                }
            }
        }

        internal fun extractXmlTagValue(xml: String, tagName: String): String? {
            val escapedTag = Regex.escape(tagName)
            val pattern = Regex(
                "<(?:[A-Za-z0-9_.-]+:)?$escapedTag(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_.-]+:)?$escapedTag>",
                setOf(RegexOption.DOT_MATCHES_ALL, RegexOption.IGNORE_CASE),
            )
            return pattern.find(xml)?.groupValues?.getOrNull(1)
        }

        internal fun parseDlnaTimeToMs(raw: String): Long? {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return null
            if (!trimmed.contains(':')) {
                val sec = trimmed.toDoubleOrNull() ?: return null
                return (sec * 1_000.0).toLong().coerceAtLeast(0L)
            }
            val parts = trimmed.split(':')
            return when (parts.size) {
                3 -> {
                    val h = parts[0].toLongOrNull() ?: return null
                    val m = parts[1].toLongOrNull() ?: return null
                    val s = parts[2].toDoubleOrNull() ?: return null
                    (((h * 3600L) + (m * 60L)) * 1_000L + (s * 1_000.0).toLong()).coerceAtLeast(0L)
                }
                2 -> {
                    val m = parts[0].toLongOrNull() ?: return null
                    val s = parts[1].toDoubleOrNull() ?: return null
                    ((m * 60L) * 1_000L + (s * 1_000.0).toLong()).coerceAtLeast(0L)
                }
                else -> null
            }
        }

        internal fun formatDlnaTime(ms: Long): String {
            val totalSec = (ms / 1_000L).coerceAtLeast(0L)
            val hours = totalSec / 3600L
            val minutes = (totalSec % 3600L) / 60L
            val seconds = totalSec % 60L
            return String.format(Locale.US, "%02d:%02d:%02d", hours, minutes, seconds)
        }

        private val SCPD_AVTRANSPORT_XML = """<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <actionList>
    <action><name>SetAVTransportURI</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>CurrentURI</name><direction>in</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
      <argument><name>CurrentURIMetaData</name><direction>in</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>Play</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Speed</name><direction>in</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>Pause</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>Stop</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>Seek</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Unit</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekMode</relatedStateVariable></argument>
      <argument><name>Target</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekTarget</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetPositionInfo</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Track</name><direction>out</direction><relatedStateVariable>CurrentTrack</relatedStateVariable></argument>
      <argument><name>TrackDuration</name><direction>out</direction><relatedStateVariable>CurrentTrackDuration</relatedStateVariable></argument>
      <argument><name>TrackMetaData</name><direction>out</direction><relatedStateVariable>CurrentTrackMetaData</relatedStateVariable></argument>
      <argument><name>TrackURI</name><direction>out</direction><relatedStateVariable>CurrentTrackURI</relatedStateVariable></argument>
      <argument><name>RelTime</name><direction>out</direction><relatedStateVariable>RelativeTimePosition</relatedStateVariable></argument>
      <argument><name>AbsTime</name><direction>out</direction><relatedStateVariable>AbsoluteTimePosition</relatedStateVariable></argument>
      <argument><name>RelCount</name><direction>out</direction><relatedStateVariable>RelativeCounterPosition</relatedStateVariable></argument>
      <argument><name>AbsCount</name><direction>out</direction><relatedStateVariable>AbsoluteCounterPosition</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetTransportInfo</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>CurrentTransportState</name><direction>out</direction><relatedStateVariable>TransportState</relatedStateVariable></argument>
      <argument><name>CurrentTransportStatus</name><direction>out</direction><relatedStateVariable>TransportStatus</relatedStateVariable></argument>
      <argument><name>CurrentSpeed</name><direction>out</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetMediaInfo</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>NrTracks</name><direction>out</direction><relatedStateVariable>NumberOfTracks</relatedStateVariable></argument>
      <argument><name>MediaDuration</name><direction>out</direction><relatedStateVariable>CurrentMediaDuration</relatedStateVariable></argument>
      <argument><name>CurrentURI</name><direction>out</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
      <argument><name>CurrentURIMetaData</name><direction>out</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
      <argument><name>NextURI</name><direction>out</direction><relatedStateVariable>NextAVTransportURI</relatedStateVariable></argument>
      <argument><name>NextURIMetaData</name><direction>out</direction><relatedStateVariable>NextAVTransportURIMetaData</relatedStateVariable></argument>
      <argument><name>PlayMedium</name><direction>out</direction><relatedStateVariable>PlaybackStorageMedium</relatedStateVariable></argument>
      <argument><name>RecordMedium</name><direction>out</direction><relatedStateVariable>RecordStorageMedium</relatedStateVariable></argument>
      <argument><name>WriteStatus</name><direction>out</direction><relatedStateVariable>RecordMediumWriteStatus</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetDeviceCapabilities</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>PlayMedia</name><direction>out</direction><relatedStateVariable>PossiblePlaybackStorageMedia</relatedStateVariable></argument>
      <argument><name>RecMedia</name><direction>out</direction><relatedStateVariable>PossibleRecordStorageMedia</relatedStateVariable></argument>
      <argument><name>RecQualityModes</name><direction>out</direction><relatedStateVariable>PossibleRecordQualityModes</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetTransportSettings</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>PlayMode</name><direction>out</direction><relatedStateVariable>CurrentPlayMode</relatedStateVariable></argument>
      <argument><name>RecQualityMode</name><direction>out</direction><relatedStateVariable>CurrentRecordQualityMode</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetCurrentTransportActions</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Actions</name><direction>out</direction><relatedStateVariable>CurrentTransportActions</relatedStateVariable></argument>
    </argumentList></action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes"><name>LastChange</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>AVTransportURI</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>AVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>NextAVTransportURI</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>NextAVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>TransportState</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>TransportStatus</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>TransportPlaySpeed</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekMode</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekTarget</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentTrack</name><dataType>ui4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>NumberOfTracks</name><dataType>ui4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentTrackDuration</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentMediaDuration</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentTrackMetaData</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentTrackURI</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>RelativeTimePosition</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>AbsoluteTimePosition</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>RelativeCounterPosition</name><dataType>i4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>AbsoluteCounterPosition</name><dataType>i4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>PlaybackStorageMedium</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>RecordStorageMedium</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>RecordMediumWriteStatus</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>PossiblePlaybackStorageMedia</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>PossibleRecordStorageMedia</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>PossibleRecordQualityModes</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentPlayMode</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentRecordQualityMode</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>CurrentTransportActions</name><dataType>string</dataType></stateVariable>
  </serviceStateTable>
</scpd>
"""

        private val SCPD_RENDERINGCONTROL_XML = """<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <actionList>
    <action><name>GetVolume</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
      <argument><name>CurrentVolume</name><direction>out</direction><relatedStateVariable>Volume</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>SetVolume</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
      <argument><name>DesiredVolume</name><direction>in</direction><relatedStateVariable>Volume</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetMute</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
      <argument><name>CurrentMute</name><direction>out</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>SetMute</name><argumentList>
      <argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
      <argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
      <argument><name>DesiredMute</name><direction>in</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
    </argumentList></action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes"><name>LastChange</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_Channel</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>Volume</name><dataType>ui2</dataType><allowedValueRange><minimum>0</minimum><maximum>100</maximum><step>1</step></allowedValueRange></stateVariable>
    <stateVariable sendEvents="no"><name>Mute</name><dataType>boolean</dataType></stateVariable>
  </serviceStateTable>
</scpd>
"""

        private val SCPD_CONNECTIONMANAGER_XML = """<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <actionList>
    <action><name>GetProtocolInfo</name><argumentList>
      <argument><name>Source</name><direction>out</direction><relatedStateVariable>SourceProtocolInfo</relatedStateVariable></argument>
      <argument><name>Sink</name><direction>out</direction><relatedStateVariable>SinkProtocolInfo</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetCurrentConnectionIDs</name><argumentList>
      <argument><name>ConnectionIDs</name><direction>out</direction><relatedStateVariable>CurrentConnectionIDs</relatedStateVariable></argument>
    </argumentList></action>
    <action><name>GetCurrentConnectionInfo</name><argumentList>
      <argument><name>ConnectionID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
      <argument><name>RcsID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_RcsID</relatedStateVariable></argument>
      <argument><name>AVTransportID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_AVTransportID</relatedStateVariable></argument>
      <argument><name>ProtocolInfo</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ProtocolInfo</relatedStateVariable></argument>
      <argument><name>PeerConnectionManager</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionManager</relatedStateVariable></argument>
      <argument><name>PeerConnectionID</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionID</relatedStateVariable></argument>
      <argument><name>Direction</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_Direction</relatedStateVariable></argument>
      <argument><name>Status</name><direction>out</direction><relatedStateVariable>A_ARG_TYPE_ConnectionStatus</relatedStateVariable></argument>
    </argumentList></action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="yes"><name>SourceProtocolInfo</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="yes"><name>SinkProtocolInfo</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="yes"><name>CurrentConnectionIDs</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionStatus</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionManager</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_Direction</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_ProtocolInfo</name><dataType>string</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionID</name><dataType>i4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_AVTransportID</name><dataType>i4</dataType></stateVariable>
    <stateVariable sendEvents="no"><name>A_ARG_TYPE_RcsID</name><dataType>i4</dataType></stateVariable>
  </serviceStateTable>
</scpd>
"""
    }
}
