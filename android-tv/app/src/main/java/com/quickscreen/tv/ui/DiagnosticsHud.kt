package com.quickscreen.tv.ui

import android.app.ActivityManager
import android.content.Context
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Debug
import android.os.Process
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.quickscreen.tv.airplay.ExoVideoDiagnostics
import com.quickscreen.tv.coordinator.CastSessionSnapshot
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.service.QuickScreenForegroundService
import com.quickscreen.tv.service.hudLine
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.util.Locale
import kotlin.math.abs
import kotlin.math.roundToInt

enum class NetworkQualityTier(val label: String, val badgeColorHex: Long) {
    EXCELLENT("优秀", 0xFF4ADE80),
    GOOD("良好", 0xFF86EFAC),
    FAIR("一般", 0xFFFCD34D),
    POOR("较差", 0xFFF87171),
    IDLE("待机", 0xFF94A3B8),
}

data class TvDiagnosticsSnapshot(
    val tvResolutionLine: String = "",
    val tvModelLine: String = "",
    val androidVersionLine: String = "",
    val networkLine: String = "",
    val discoveryLine: String = "",
    val cpuLine: String = "",
    val memoryLine: String = "",
    val hwDecodersLine: String = "",
    val isCasting: Boolean = false,
    val castHeaderLine: String = "空闲待机 · 等待投屏连接",
    val videoStreamLine: String? = null,
    val bitrateBandwidthLine: String? = null,
    val networkQualityTier: NetworkQualityTier = NetworkQualityTier.IDLE,
    val networkQualityLatencyLine: String? = null,
    val videoTracksLine: String? = null,
    val startupLine: String? = null,
    val extraDetailLine: String? = null,
    val directMedia: DirectMediaHud? = null,
    val audioRows: List<Pair<String, String>> = emptyList(),
)

internal data class ProcStatCpuSample(
    val totalTicks: Long,
    val idleTicks: Long,
)

internal data class ProcSelfCpuSample(
    val procTicks: Long,
    val wallMs: Long,
)

internal data class QsdReceiverStats(
    val sessionId: String = "",
    val clientName: String = "",
    val clientIp: String = "",
    val clientPlatform: String = "",
    val transport: String = "",
    val selectedCodec: String = "",
    val encoder: String? = null,
    val mode: String = "",
    val width: Int = 0,
    val height: Int = 0,
    val targetFps: Int = 0,
    val rttMs: Double? = null,
    val rttJitterMs: Double? = null,
    val rxVideoBytes: Long = 0L,
    val rxAudioBytes: Long = 0L,
    val rxVideoFrames: Long = 0L,
    val rxAudioFrames: Long = 0L,
    val media: DirectMediaStats? = null,
    val audio: DirectAudioNetwork? = null,
    val rxPackets: Long = 0L,
    val nackSentPackets: Long = 0L,
    val forceIdrCount: Long = 0L,
)

private val diagnosticsJson = Json { ignoreUnknownKeys = true }

// Only show known labels. Never display free-form sender metadata on a public TV.
internal fun videoEncoderLabel(encoder: String?): String = when (encoder) {
    "hardware" -> "硬编"
    "software" -> "软编"
    else -> "编码未知"
}

internal fun parseQsdReceiverStatsJson(rawJson: String?): QsdReceiverStats? {
    if (rawJson.isNullOrBlank()) return null
    val obj = runCatching { diagnosticsJson.parseToJsonElement(rawJson).jsonObject }.getOrNull() ?: return null
    return QsdReceiverStats(
        sessionId = (obj["session_id"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        clientName = (obj["client_name"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        clientIp = (obj["client_ip"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        clientPlatform = (obj["client_platform"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        transport = (obj["transport"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        encoder = (obj["encoder"] as? JsonPrimitive)?.contentOrNull,
        selectedCodec = (obj["selected_codec"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        mode = (obj["mode"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
        width = (obj["width"] as? JsonPrimitive)?.intOrNull ?: 0,
        height = (obj["height"] as? JsonPrimitive)?.intOrNull ?: 0,
        targetFps = (obj["target_fps"] as? JsonPrimitive)?.intOrNull ?: 0,
        rttMs = (obj["rtt_ms"] as? JsonPrimitive)?.doubleOrNull,
        rttJitterMs = (obj["rtt_jitter_ms"] as? JsonPrimitive)?.doubleOrNull,
        rxVideoBytes = (obj["rx_video_bytes"] as? JsonPrimitive)?.longOrNull ?: 0L,
        rxAudioBytes = (obj["rx_audio_bytes"] as? JsonPrimitive)?.longOrNull ?: 0L,
        rxVideoFrames = (obj["rx_video_frames"] as? JsonPrimitive)?.longOrNull ?: 0L,
        rxAudioFrames = (obj["rx_audio_frames"] as? JsonPrimitive)?.longOrNull ?: 0L,
        media = DirectMediaStats(obj),
        audio = DirectAudioNetwork(obj),
        rxPackets = (obj["rx_packets"] as? JsonPrimitive)?.longOrNull ?: 0L,
        nackSentPackets = (obj["nack_sent_packets"] as? JsonPrimitive)?.longOrNull ?: 0L,
        forceIdrCount = (obj["force_idr_count"] as? JsonPrimitive)?.longOrNull ?: 0L,
    )
}

internal fun parseProcStatCpuLine(firstLine: String?): ProcStatCpuSample? {
    if (firstLine.isNullOrBlank()) return null
    val parts = firstLine.trim().split(Regex("\\s+"))
    if (parts.size < 5 || parts[0] != "cpu") return null
    val nums = parts.drop(1).mapNotNull { it.toLongOrNull() }
    if (nums.size < 4) return null
    val idle = nums[3] + (nums.getOrNull(4) ?: 0L)
    val total = nums.sum()
    return ProcStatCpuSample(totalTicks = total, idleTicks = idle)
}

internal fun computeSystemCpuUsagePct(prev: ProcStatCpuSample?, cur: ProcStatCpuSample?): Int? {
    if (prev == null || cur == null) return null
    val totalDelta = cur.totalTicks - prev.totalTicks
    val idleDelta = cur.idleTicks - prev.idleTicks
    if (totalDelta <= 0L) return null
    val busy = (totalDelta - idleDelta).coerceAtLeast(0L)
    return ((busy.toDouble() / totalDelta.toDouble()) * 100.0).roundToInt().coerceIn(0, 100)
}

internal fun parseProcSelfStatTicks(rawStat: String?): Long? {
    if (rawStat.isNullOrBlank()) return null
    val closeParen = rawStat.lastIndexOf(')')
    if (closeParen < 0 || closeParen + 2 >= rawStat.length) return null
    // Fields after ") ": index 0 is state (field 3), so utime (field 14) is index 11, stime (field 15) is index 12.
    val fields = rawStat.substring(closeParen + 2).trim().split(Regex("\\s+"))
    if (fields.size <= 12) return null
    val utime = fields[11].toLongOrNull() ?: return null
    val stime = fields[12].toLongOrNull() ?: return null
    return utime + stime
}

internal fun computeProcessCpuUsagePct(
    prev: ProcSelfCpuSample?,
    cur: ProcSelfCpuSample?,
    coreCount: Int,
    clockTicksPerSec: Long = 100L,
): Int? {
    if (prev == null || cur == null || coreCount <= 0 || clockTicksPerSec <= 0L) return null
    val tickDelta = (cur.procTicks - prev.procTicks).coerceAtLeast(0L)
    val wallMs = cur.wallMs - prev.wallMs
    if (wallMs <= 100L) return null
    val procSeconds = tickDelta.toDouble() / clockTicksPerSec.toDouble()
    val wallSeconds = wallMs.toDouble() / 1_000.0
    val normalized = (procSeconds / (wallSeconds * coreCount.toDouble())) * 100.0
    return normalized.roundToInt().coerceIn(0, 100)
}

internal fun computeBitrateMbps(deltaBytes: Long, deltaMs: Long): Double {
    if (deltaBytes <= 0L || deltaMs <= 0L) return 0.0
    return (deltaBytes.toDouble() * 8.0) / (deltaMs.toDouble() * 1_000.0)
}

internal fun evaluateNetworkQuality(
    isGracePeriod: Boolean,
    rttMs: Double?,
    jitterMs: Double?,
    nackDelta: Long,
    droppedFrameDelta: Long,
    wifiRssiDbm: Int?,
): NetworkQualityTier {
    if (isGracePeriod) return NetworkQualityTier.POOR
    var score = 100
    if (rttMs != null) {
        when {
            rttMs > 80.0 -> score -= 50
            rttMs > 35.0 -> score -= 28
            rttMs > 15.0 -> score -= 12
        }
    }
    if (jitterMs != null) {
        when {
            jitterMs > 25.0 -> score -= 30
            jitterMs > 10.0 -> score -= 15
            jitterMs > 4.0 -> score -= 5
        }
    }
    if (nackDelta > 20L) score -= 35 else if (nackDelta > 5L) score -= 18 else if (nackDelta > 0L) score -= 6
    if (droppedFrameDelta > 10L) score -= 25 else if (droppedFrameDelta > 2L) score -= 10
    if (wifiRssiDbm != null && wifiRssiDbm < 0 && wifiRssiDbm > -120) {
        when {
            wifiRssiDbm < -80 -> score -= 30
            wifiRssiDbm < -70 -> score -= 15
            wifiRssiDbm < -62 -> score -= 5
        }
    }
    return when {
        score >= 85 -> NetworkQualityTier.EXCELLENT
        score >= 68 -> NetworkQualityTier.GOOD
        score >= 45 -> NetworkQualityTier.FAIR
        else -> NetworkQualityTier.POOR
    }
}

internal fun formatPlatformLabel(rawPlatform: String?): String {
    val clean = rawPlatform?.trim().orEmpty()
    if (clean.isEmpty()) return "未知平台"
    return when (clean.lowercase(Locale.US)) {
        "macos", "mac", "darwin" -> "macOS"
        "windows", "win", "win32", "win64" -> "Windows"
        "ios" -> "iOS"
        "ipados" -> "iPadOS"
        "android" -> "Android"
        "linux" -> "Linux"
        else -> clean
    }
}

internal fun formatMbps(mbps: Double): String = when {
    mbps <= 0.0 -> "0.00 Mbps"
    mbps < 1.0 -> String.format(Locale.US, "%.0f kbps", mbps * 1_000.0)
    else -> String.format(Locale.US, "%.2f Mbps", mbps)
}

internal fun formatMs(ms: Double?): String =
    if (ms == null || ms < 0.0 || !ms.isFinite()) "--" else String.format(Locale.US, "%.1f ms", ms)

class TvDiagnosticsCollector(
    private val context: Context,
) {
    private var prevSysCpu: ProcStatCpuSample? = null
    private var prevProcCpu: ProcSelfCpuSample? = null
    private var prevSampleWallMs: Long = 0L
    private var prevUidRxBytes: Long = -1L
    private val directVideoRate = DirectVideoRate()
    private val directAudioHud = DirectAudioHud()
    private var prevQsdNacks: Long = 0L
    private var prevAirPlayVideoBytes: Long = 0L
    private var prevAirPlayAudioBytes: Long = 0L
    private var prevDecoderInputFrames: Long = 0L
    private var prevDecoderRenderedFrames: Long = 0L
    private var prevDecoderDroppedFrames: Long = 0L
    private var prevDecoderInputBytes: Long = 0L
    private var lastTrackedSessionId: String? = null

    private var lastProbeIp: String? = null
    private var lastProbeAtMs: Long = 0L
    private var cachedProbeRttMs: Double? = null
    private var cachedProbeJitterMs: Double? = null

    private val staticDeviceModel: String by lazy { buildDeviceModelLine() }
    private val staticAndroidVersion: String by lazy { buildAndroidVersionLine() }
    private val staticCpuHardware: String by lazy { detectCpuHardwareName() }
    private val staticHwDecoders: String by lazy { queryHardwareDecoderInventory() }

    fun collect(
        service: QuickScreenForegroundService,
        uiState: QuickScreenUiState,
        exoDiag: ExoVideoDiagnostics?,
    ): TvDiagnosticsSnapshot {
        val nowMs = System.currentTimeMillis()
        val deltaMs = if (prevSampleWallMs > 0L) (nowMs - prevSampleWallMs).coerceAtLeast(100L) else 1_000L
        val session = service.coordinator.state.value

        if (session.sessionId != lastTrackedSessionId) {
            lastTrackedSessionId = session.sessionId
            directAudioHud.reset()
            prevQsdNacks = 0L
            prevAirPlayVideoBytes = 0L
            prevAirPlayAudioBytes = 0L
            prevDecoderInputFrames = 0L
            prevDecoderRenderedFrames = 0L
            prevDecoderDroppedFrames = 0L
            prevDecoderInputBytes = 0L
            cachedProbeRttMs = null
            cachedProbeJitterMs = null
            lastProbeIp = null
            lastProbeAtMs = 0L
        }

        // 1. TV Display resolution & UI metrics
        val dm = context.resources.displayMetrics
        val tvResolutionLine = formatDisplayDiagnostics(uiState, dm.widthPixels, dm.heightPixels, dm.density)

        // 2. Network & Wi-Fi details
        val wifiMetrics = readWifiMetrics()
        val networkLine = buildNetworkLine(uiState, wifiMetrics)

        // 3. CPU usage, cores, freq, temp
        val cpuLine = buildCpuLine(nowMs)

        // 4. Memory (System RAM + App PSS)
        val memoryLine = buildMemoryLine()

        // 5. UID RX throughput delta (covers HLS/DLNA/AirPlay/QSD sockets)
        val curUidRx = runCatching { TrafficStats.getUidRxBytes(Process.myUid()) }.getOrDefault(-1L)
        val uidRxMbps = if (curUidRx >= 0L && prevUidRxBytes >= 0L && curUidRx >= prevUidRxBytes) {
            computeBitrateMbps(curUidRx - prevUidRxBytes, deltaMs)
        } else {
            0.0
        }
        if (curUidRx >= 0L) prevUidRxBytes = curUidRx

        // 6. Active cast connection & media telemetry
        val isCasting = session.isBusy
        val decStats = service.videoDecoder.snapshotStats()

        val activeDecoderTag = when {
            session.state == CastState.CASTING_AP_VIDEO && exoDiag != null -> {
                val hwTag = if (exoDiag.isHardware) "硬解" else "软解"
                "当前: ${exoDiag.decoderName ?: "ExoPlayer"} ($hwTag)"
            }
            (session.state == CastState.CASTING_QSD ||
                session.state == CastState.CASTING_AP_MIRROR ||
                session.state == CastState.RECONNECT_GRACE) && !decStats.decoderName.isNullOrBlank() -> {
                val hwTag = if (decStats.isHardware) "硬解" else "软解"
                "当前: ${decStats.decoderName} ($hwTag)"
            }
            else -> null
        }
        val hwDecodersLine = listOfNotNull(staticHwDecoders, activeDecoderTag).joinToString(" | ")

        if (!isCasting) {
            prevSampleWallMs = nowMs
            val enginesSummary = buildString {
                append("空闲待机 · Direct ")
                append(if (uiState.directListening) ":${uiState.directPort}" else "未就绪")
                append(" · AirPlay ")
                append(if (uiState.airplayAvailability.listening) ":${uiState.airplayAvailability.listeningPort}" else "未就绪")
                append(" · Web :${uiState.webPort}")
            }
            return TvDiagnosticsSnapshot(
                tvResolutionLine = tvResolutionLine,
                tvModelLine = staticDeviceModel,
                androidVersionLine = staticAndroidVersion,
                networkLine = networkLine,
                discoveryLine = service.discoveryStatus().hudLine(),
                cpuLine = cpuLine,
                memoryLine = memoryLine,
                hwDecodersLine = hwDecodersLine,
                isCasting = false,
                castHeaderLine = enginesSummary,
                networkQualityTier = NetworkQualityTier.IDLE,
            )
        }

        val snapshot = when (session.state) {
            CastState.CASTING_QSD, CastState.RECONNECT_GRACE -> buildQsdSection(
                service = service,
                session = session,
                decStats = decStats,
                wifiMetrics = wifiMetrics,
                uidRxMbps = uidRxMbps,
                deltaMs = deltaMs,
                nowMs = nowMs,
            )
            CastState.CASTING_AP_MIRROR -> buildAirPlayMirrorSection(
                service = service,
                session = session,
                decStats = decStats,
                wifiMetrics = wifiMetrics,
                uidRxMbps = uidRxMbps,
                deltaMs = deltaMs,
                nowMs = nowMs,
            )
            CastState.CASTING_AP_VIDEO -> buildDirectVideoSection(
                service = service,
                session = session,
                exoDiag = exoDiag,
                wifiMetrics = wifiMetrics,
                uidRxMbps = uidRxMbps,
                nowMs = nowMs,
            )
            CastState.CASTING_AP_AUDIO -> buildAirPlayAudioSection(
                service = service,
                wifiMetrics = wifiMetrics,
                uidRxMbps = uidRxMbps,
                deltaMs = deltaMs,
                nowMs = nowMs,
            )
            else -> null
        }

        prevSampleWallMs = nowMs
        return TvDiagnosticsSnapshot(
            tvResolutionLine = tvResolutionLine,
            tvModelLine = staticDeviceModel,
            androidVersionLine = staticAndroidVersion,
            networkLine = networkLine,
            discoveryLine = service.discoveryStatus().hudLine(),
            cpuLine = cpuLine,
            memoryLine = memoryLine,
            hwDecodersLine = hwDecodersLine,
            isCasting = true,
            castHeaderLine = snapshot?.castHeaderLine ?: "投屏中",
            videoStreamLine = snapshot?.videoStreamLine,
            bitrateBandwidthLine = snapshot?.bitrateBandwidthLine,
            networkQualityTier = snapshot?.networkQualityTier ?: NetworkQualityTier.GOOD,
            networkQualityLatencyLine = snapshot?.networkQualityLatencyLine,
            startupLine = exoDiag?.startup?.takeIf { session.state == CastState.CASTING_AP_VIDEO },
            videoTracksLine = exoDiag?.availableVideo?.takeIf {
                session.state == CastState.CASTING_AP_VIDEO && it.isNotBlank()
            },
            extraDetailLine = snapshot?.extraDetailLine,
            directMedia = snapshot?.directMedia,
            audioRows = snapshot?.audioRows.orEmpty(),
        )
    }

    private data class CastSectionResult(
        val castHeaderLine: String,
        val videoStreamLine: String,
        val bitrateBandwidthLine: String,
        val networkQualityTier: NetworkQualityTier,
        val networkQualityLatencyLine: String,
        val extraDetailLine: String? = null,
        val directMedia: DirectMediaHud? = null,
        val audioRows: List<Pair<String, String>> = emptyList(),
    )

    private fun buildQsdSection(
        service: QuickScreenForegroundService,
        session: CastSessionSnapshot,
        decStats: com.quickscreen.tv.media.SurfaceDecoderStats,
        wifiMetrics: WifiLinkMetrics,
        uidRxMbps: Double,
        deltaMs: Long,
        nowMs: Long,
    ): CastSectionResult {
        val qsd = parseQsdReceiverStatsJson(service.coreBridge.getSessionStatsJson())
            ?.takeIf { it.sessionId.isNotBlank() && it.sessionId == session.sessionId }
        val clientIp = qsd?.clientIp?.takeIf { it.isNotBlank() } ?: "--"
        val modeLabel = when (session.activeMode) {
            "extend" -> "扩展副屏"
            "app_window" -> "应用窗口"
            else -> "镜像屏幕"
        }

        val nackDelta = if (qsd != null && qsd.nackSentPackets >= prevQsdNacks) {
            qsd.nackSentPackets - prevQsdNacks
        } else {
            0L
        }
        if (qsd != null) {
            prevQsdNacks = qsd.nackSentPackets
        }

        val inFps = ((decStats.inputFrames - prevDecoderInputFrames).coerceAtLeast(0L) * 1_000.0) / deltaMs.toDouble()
        val outFps = ((decStats.renderedFrames - prevDecoderRenderedFrames).coerceAtLeast(0L) * 1_000.0) / deltaMs.toDouble()
        val droppedDelta = (decStats.droppedFrames - prevDecoderDroppedFrames).coerceAtLeast(0L)
        prevDecoderInputFrames = decStats.inputFrames
        prevDecoderRenderedFrames = decStats.renderedFrames
        prevDecoderDroppedFrames = decStats.droppedFrames
        prevDecoderInputBytes = decStats.inputBytes

        val videoRate = directVideoRate.sample(session, qsd, System.nanoTime() / 1_000_000L)

        val probedRtt = maybeProbeLanRtt(clientIp, nowMs)
        val effectiveRttMs = qsd?.rttMs ?: probedRtt.first
        val effectiveJitterMs = qsd?.rttJitterMs ?: probedRtt.second ?: decStats.frameIntervalJitterMs.takeIf { it > 0.0 }

        val quality = evaluateNetworkQuality(
            isGracePeriod = session.state == CastState.RECONNECT_GRACE,
            rttMs = effectiveRttMs,
            jitterMs = effectiveJitterMs,
            nackDelta = nackDelta,
            droppedFrameDelta = droppedDelta,
            wifiRssiDbm = wifiMetrics.rssiDbm,
        )

        val streamW = decStats.outputWidth.takeIf { it > 0 } ?: session.videoWidth
        val streamH = decStats.outputHeight.takeIf { it > 0 } ?: session.videoHeight
        val codecStr = (session.videoCodec ?: qsd?.selectedCodec ?: "h265").uppercase(Locale.US)
        val audioRows = if (session.audioEnabled && session.state == CastState.CASTING_QSD) {
            val output = service.audioSink.direct?.takeIf { it.session == session.sessionId && !it.closed }
            directAudioHud.rows(qsd, output?.snapshot(), service.videoDecoder.directAudioAheadMs(), System.nanoTime() / 1_000_000L)
        } else {
            directAudioHud.reset()
            listOf("声音通道" to if (session.audioEnabled) "等待重连" else "已关闭")
        }

        val bwLabel = buildBandwidthLabel(wifiMetrics, null, uidRxMbps)
        val header = if (session.state == CastState.RECONNECT_GRACE) {
            "QuickScreen Direct · 断网保活重连 (${session.graceRemainingSec}s)"
        } else {
            "QuickScreen Direct · $modeLabel"
        }

        return CastSectionResult(
            castHeaderLine = header,
            videoStreamLine = String.format(
                Locale.US,
                "%s %dx%d | 接收 %.1f / 渲染 %.1f fps | 丢帧 %d",
                "$codecStr · ${videoEncoderLabel(qsd?.encoder)}",
                streamW,
                streamH,
                inFps,
                outFps,
                decStats.droppedFrames,
            ),
            directMedia = DirectMediaHud(session, qsd),
            audioRows = audioRows,
            bitrateBandwidthLine = "视频实收 $videoRate | 带宽 $bwLabel",
            networkQualityTier = quality,
            networkQualityLatencyLine = String.format(
                Locale.US,
                "质量 %s | RTT %s | 抖动 %s | 解码延迟 %s (最近 %s)",
                quality.label,
                formatMs(effectiveRttMs),
                formatMs(effectiveJitterMs),
                formatMs(decStats.avgDecodeMs.takeIf { it > 0.0 }),
                formatMs(decStats.lastDecodeMs.takeIf { it > 0.0 }),
            ),
            extraDetailLine = "NACK ${qsd?.nackSentPackets ?: 0} (+$nackDelta/s) | PLI ${decStats.pliRequests + (qsd?.forceIdrCount ?: 0)} | 关键帧 ${decStats.keyFrames}",
        )
    }

    private fun buildAirPlayMirrorSection(
        service: QuickScreenForegroundService,
        session: CastSessionSnapshot,
        decStats: com.quickscreen.tv.media.SurfaceDecoderStats,
        wifiMetrics: WifiLinkMetrics,
        uidRxMbps: Double,
        deltaMs: Long,
        nowMs: Long,
    ): CastSectionResult {
        val ap = service.uxPlayBridge.getDiagnosticsSnapshot()
        val clientIp = ap?.clientIp?.takeIf { it.isNotBlank() } ?: "--"
        val vBytesDelta = if (ap != null && ap.rxVideoBytes >= prevAirPlayVideoBytes) {
            ap.rxVideoBytes - prevAirPlayVideoBytes
        } else {
            (decStats.inputBytes - prevDecoderInputBytes).coerceAtLeast(0L)
        }
        val aBytesDelta = if (ap != null && ap.rxAudioBytes >= prevAirPlayAudioBytes) {
            ap.rxAudioBytes - prevAirPlayAudioBytes
        } else {
            0L
        }
        if (ap != null) {
            prevAirPlayVideoBytes = ap.rxVideoBytes
            prevAirPlayAudioBytes = ap.rxAudioBytes
        }

        val inFps = ((decStats.inputFrames - prevDecoderInputFrames).coerceAtLeast(0L) * 1_000.0) / deltaMs.toDouble()
        val outFps = ((decStats.renderedFrames - prevDecoderRenderedFrames).coerceAtLeast(0L) * 1_000.0) / deltaMs.toDouble()
        val droppedDelta = (decStats.droppedFrames - prevDecoderDroppedFrames).coerceAtLeast(0L)
        prevDecoderInputFrames = decStats.inputFrames
        prevDecoderRenderedFrames = decStats.renderedFrames
        prevDecoderDroppedFrames = decStats.droppedFrames
        prevDecoderInputBytes = decStats.inputBytes

        val videoMbps = computeBitrateMbps(vBytesDelta, deltaMs)
        val audioKbps = computeBitrateMbps(aBytesDelta, deltaMs) * 1_000.0
        val (rttMs, probeJitter) = maybeProbeLanRtt(clientIp, nowMs)
        val jitterMs = probeJitter ?: decStats.frameIntervalJitterMs.takeIf { it > 0.0 }
        val quality = evaluateNetworkQuality(
            isGracePeriod = false,
            rttMs = rttMs,
            jitterMs = jitterMs,
            nackDelta = 0L,
            droppedFrameDelta = droppedDelta,
            wifiRssiDbm = wifiMetrics.rssiDbm,
        )

        val streamW = decStats.outputWidth.takeIf { it > 0 } ?: session.videoWidth
        val streamH = decStats.outputHeight.takeIf { it > 0 } ?: session.videoHeight
        val codecStr = (session.videoCodec ?: "h264").uppercase(Locale.US)
        val bwLabel = buildBandwidthLabel(wifiMetrics, null, uidRxMbps)

        return CastSectionResult(
            castHeaderLine = "AirPlay 屏幕镜像 · 视频 TCP" +
                if ((ap?.rxAudioBytes ?: 0L) > 0L) " · 音频 RAOP/RTP UDP" else "",
            videoStreamLine = String.format(
                Locale.US,
                "%s %dx%d | 接收 %.1f / 渲染 %.1f fps | 丢帧 %d | 音频 %.0f kbps",
                "$codecStr · ${videoEncoderLabel(null)}",
                streamW,
                streamH,
                inFps,
                outFps,
                decStats.droppedFrames,
                audioKbps,
            ) + service.airPlayOffer.let { offer ->
                val actual = if (decStats.outputWidth > 0 && decStats.outputHeight > 0)
                    "${decStats.outputWidth}×${decStats.outputHeight}" else "等待首帧"
                val warning = if (decStats.decoderName != null && !decStats.isHardware &&
                    (maxOf(streamW, streamH) > 3840 || minOf(streamW, streamH) > 2160))
                    " · 软件解码，建议改用 4K 或 Direct" else ""
                "\n镜像协商  声明 ${offer.width}×${offer.height} @${offer.fps} fps | 实收 $actual$warning"
            },
            bitrateBandwidthLine = "实时码率 ${formatMbps(videoMbps)} | 带宽 $bwLabel",
            networkQualityTier = quality,
            networkQualityLatencyLine = String.format(
                Locale.US,
                "质量 %s | RTT %s | 帧抖动 %s | 解码延迟 %s",
                quality.label,
                formatMs(rttMs),
                formatMs(jitterMs),
                formatMs(decStats.avgDecodeMs.takeIf { it > 0.0 }),
            ),
            extraDetailLine = "关键帧 ${decStats.keyFrames} | 已渲染帧 ${decStats.renderedFrames}",
        )
    }

    private fun buildDirectVideoSection(
        service: QuickScreenForegroundService,
        session: CastSessionSnapshot,
        exoDiag: ExoVideoDiagnostics?,
        wifiMetrics: WifiLinkMetrics,
        uidRxMbps: Double,
        nowMs: Long,
    ): CastSectionResult {
        val isDlna = session.activeMode == "dlna_video"
        val ap = if (!isDlna) service.uxPlayBridge.getDiagnosticsSnapshot() else null
        val clientIp = if (isDlna) {
            service.dlnaServer.activeControllerIp ?: "--"
        } else {
            ap?.clientIp?.takeIf { it.isNotBlank() } ?: "--"
        }
        val (rttMs, jitterMs) = maybeProbeLanRtt(clientIp, nowMs)

        val renderFps = exoDiag?.outputFps ?: 0.0
        val droppedDelta = exoDiag?.recentDrops ?: 0

        val quality = evaluateNetworkQuality(
            isGracePeriod = false,
            rttMs = rttMs,
            jitterMs = jitterMs,
            nackDelta = 0L,
            droppedFrameDelta = droppedDelta.toLong(),
            wifiRssiDbm = wifiMetrics.rssiDbm,
        )

        val streamW = exoDiag?.width?.takeIf { it > 0 } ?: session.videoWidth
        val streamH = exoDiag?.height?.takeIf { it > 0 } ?: session.videoHeight
        val codecStr = exoDiag?.videoCodec ?: "HLS/MP4"
        val trackMbps = (exoDiag?.trackBitrateBps ?: 0).toDouble() / 1_000_000.0
        val abrMbps = (exoDiag?.estimatedBandwidthBps ?: 0L).toDouble() / 1_000_000.0
        val bitrateStr = if (trackMbps > 0.05) {
            formatMbps(trackMbps)
        } else {
            "未知"
        }
        val bwLabel = buildBandwidthLabel(wifiMetrics, abrMbps.takeIf { it > 0.05 }, uidRxMbps)
        val bufSec = (exoDiag?.bufferedMs ?: 0L) / 1_000.0

        return CastSectionResult(
            castHeaderLine = (if (isDlna) "DLNA 视频投屏" else "AirPlay 视频直投") +
                " · " + (exoDiag?.mediaProtocol ?: "媒体协议未知"),
            videoStreamLine = String.format(
                Locale.US,
                "%s %dx%d %s | 输出 %.1f fps | 丢帧 +%d / 累计 %d | 缓冲 %.1fs",
                codecStr,
                streamW,
                streamH,
                com.quickscreen.tv.airplay.speedLabel(exoDiag?.speed ?: 1f),
                renderFps,
                droppedDelta,
                exoDiag?.droppedFrames ?: 0,
                bufSec,
            ),
            bitrateBandwidthLine = "轨道标称 $bitrateStr | 带宽 $bwLabel",
            networkQualityTier = quality,
            networkQualityLatencyLine = String.format(
                Locale.US,
                "质量 %s | 控制端 RTT %s | 抖动 %s | 帧处理偏移 %s",
                quality.label,
                formatMs(rttMs),
                formatMs(jitterMs),
                formatMs(exoDiag?.avgProcessingOffsetMs),
            ),
        )
    }

    private fun buildAirPlayAudioSection(
        service: QuickScreenForegroundService,
        wifiMetrics: WifiLinkMetrics,
        uidRxMbps: Double,
        deltaMs: Long,
        nowMs: Long,
    ): CastSectionResult {
        val ap = service.uxPlayBridge.getDiagnosticsSnapshot()
        val clientIp = ap?.clientIp?.takeIf { it.isNotBlank() } ?: "--"
        val aBytesDelta = if (ap != null && ap.rxAudioBytes >= prevAirPlayAudioBytes) {
            ap.rxAudioBytes - prevAirPlayAudioBytes
        } else {
            0L
        }
        if (ap != null) prevAirPlayAudioBytes = ap.rxAudioBytes
        val audioMbps = computeBitrateMbps(aBytesDelta, deltaMs)
        val (rttMs, jitterMs) = maybeProbeLanRtt(clientIp, nowMs)
        val quality = evaluateNetworkQuality(false, rttMs, jitterMs, 0L, 0L, wifiMetrics.rssiDbm)
        val bwLabel = buildBandwidthLabel(wifiMetrics, null, uidRxMbps)
        return CastSectionResult(
            castHeaderLine = "AirPlay 音频投屏 · RAOP/RTP UDP",
            videoStreamLine = "AirPlay 音频",
            bitrateBandwidthLine = "音频码率 ${formatMbps(audioMbps)} | 带宽 $bwLabel",
            networkQualityTier = quality,
            networkQualityLatencyLine = "质量 ${quality.label} | RTT ${formatMs(rttMs)} | 抖动 ${formatMs(jitterMs)}",
        )
    }

    private fun maybeProbeLanRtt(clientIp: String, nowMs: Long): Pair<Double?, Double?> {
        if (clientIp.isBlank() || clientIp == "--" || clientIp == "127.0.0.1") {
            return cachedProbeRttMs to cachedProbeJitterMs
        }
        if (clientIp == lastProbeIp && (nowMs - lastProbeAtMs) < 2_000L) {
            return cachedProbeRttMs to cachedProbeJitterMs
        }
        lastProbeIp = clientIp
        lastProbeAtMs = nowMs
        val measured = runCatching {
            val addr = InetAddress.getByName(clientIp)
            val t0 = System.nanoTime()
            val reachable = addr.isReachable(350)
            if (reachable) {
                (System.nanoTime() - t0) / 1_000_000.0
            } else {
                // Fast TCP SYN/RST RTT fallback on LAN (even ECONNREFUSED measures true 1-RTT LAN round-trip!)
                val s0 = System.nanoTime()
                try {
                    Socket().use { sock ->
                        sock.connect(InetSocketAddress(addr, 7000), 300)
                    }
                    (System.nanoTime() - s0) / 1_000_000.0
                } catch (ce: java.net.ConnectException) {
                    (System.nanoTime() - s0) / 1_000_000.0
                } catch (_: Exception) {
                    null
                }
            }
        }.getOrNull()
        if (measured != null && measured in 0.05..2_000.0) {
            val prev = cachedProbeRttMs
            if (prev != null) {
                val delta = abs(measured - prev)
                cachedProbeJitterMs = cachedProbeJitterMs?.let { it * 0.7 + delta * 0.3 } ?: delta
            }
            cachedProbeRttMs = prev?.let { it * 0.6 + measured * 0.4 } ?: measured
        }
        return cachedProbeRttMs to cachedProbeJitterMs
    }

    private data class WifiLinkMetrics(
        val rssiDbm: Int? = null,
        val linkSpeedMbps: Int? = null,
        val freqMhz: Int? = null,
        val downstreamKbps: Int? = null,
    )

    @Suppress("DEPRECATION")
    private fun readWifiMetrics(): WifiLinkMetrics {
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        val info = runCatching { wm?.connectionInfo }.getOrNull()
        val rssi = info?.rssi?.takeIf { it in -115..-1 }
        val speed = info?.linkSpeed?.takeIf { it > 0 }
        val freq = info?.frequency?.takeIf { it > 0 }

        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val caps = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                cm?.activeNetwork?.let { cm.getNetworkCapabilities(it) }
            } else {
                null
            }
        }.getOrNull()
        val downstreamKbps = caps?.linkDownstreamBandwidthKbps?.takeIf { it > 0 }
        return WifiLinkMetrics(
            rssiDbm = rssi,
            linkSpeedMbps = speed,
            freqMhz = freq,
            downstreamKbps = downstreamKbps,
        )
    }

    private fun buildNetworkLine(uiState: QuickScreenUiState, wifi: WifiLinkMetrics): String {
        val baseNet = when (uiState.networkInfo.transport) {
            TvNetworkTransport.WIFI -> {
                val ssid = sanitizeWifiSsid(uiState.networkInfo.ssid)
                    ?: uiState.config.display.wifiSsid.trim().takeIf { it.isNotBlank() }
                    ?: "Wi-Fi"
                val band = uiState.networkInfo.bandLabel ?: wifi.freqMhz?.let {
                    when {
                        it >= 5900 -> "6GHz"
                        it >= 4900 -> "5GHz"
                        it >= 2400 -> "2.4GHz"
                        else -> null
                    }
                }
                val rssiStr = wifi.rssiDbm?.let { "${it}dBm" }
                val phyStr = (uiState.networkInfo.linkSpeedMbps ?: wifi.linkSpeedMbps)?.let { "${it}Mbps" }
                val extras = listOfNotNull(band, rssiStr, phyStr).joinToString(" · ")
                if (extras.isNotEmpty()) "Wi-Fi $ssid ($extras)" else "Wi-Fi $ssid"
            }
            TvNetworkTransport.ETHERNET -> "有线以太网"
            TvNetworkTransport.OTHER -> "局域网"
            TvNetworkTransport.DISCONNECTED -> "网络未连接"
        }
        val ipPart = uiState.lanIp.ifBlank { "--" }
        return "$baseNet | IP $ipPart"
    }

    private fun buildBandwidthLabel(
        wifi: WifiLinkMetrics,
        abrMbps: Double?,
        uidRxMbps: Double,
    ): String {
        val parts = mutableListOf<String>()
        if (abrMbps != null && abrMbps > 0.05) {
            parts += "ABR ${formatMbps(abrMbps)}"
        }
        if (wifi.linkSpeedMbps != null && wifi.linkSpeedMbps > 0) {
            parts += "PHY ${wifi.linkSpeedMbps} Mbps"
        } else if (wifi.downstreamKbps != null && wifi.downstreamKbps > 0) {
            parts += String.format(Locale.US, "链路 %.0f Mbps", wifi.downstreamKbps / 1_000.0)
        }
        if (uidRxMbps > 0.05) {
            parts += "RX ${formatMbps(uidRxMbps)}"
        }
        return if (parts.isEmpty()) "--" else parts.joinToString(" · ")
    }

    private fun buildDeviceModelLine(): String {
        val mfg = Build.MANUFACTURER.orEmpty().trim()
        val model = Build.MODEL.orEmpty().trim()
        val fullModel = if (model.startsWith(mfg, ignoreCase = true)) model else "$mfg $model".trim()
        val board = listOf(Build.DEVICE, Build.HARDWARE)
            .map { it.orEmpty().trim() }
            .filter { it.isNotEmpty() }
            .distinct()
            .joinToString("/")
        return if (board.isNotEmpty()) "$fullModel ($board)" else fullModel.ifEmpty { "Android TV" }
    }

    private fun buildAndroidVersionLine(): String {
        val abi = Build.SUPPORTED_ABIS?.firstOrNull() ?: "arm64"
        return "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT} · $abi)"
    }

    private fun detectCpuHardwareName(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val soc = Build.SOC_MODEL.orEmpty().trim()
            if (soc.isNotEmpty() && !soc.equals("unknown", ignoreCase = true)) {
                return soc
            }
        }
        val fromProc = runCatching {
            File("/proc/cpuinfo").useLines { lines ->
                lines.firstOrNull { line ->
                    line.startsWith("Hardware", ignoreCase = true) ||
                        line.startsWith("model name", ignoreCase = true)
                }?.substringAfter(':')?.trim()
            }
        }.getOrNull()
        return fromProc?.takeIf { it.isNotBlank() } ?: Build.HARDWARE.orEmpty().ifBlank { "CPU" }
    }

    private fun buildCpuLine(nowMs: Long): String {
        val cores = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)
        val sysSample = runCatching {
            File("/proc/stat").bufferedReader().use { it.readLine() }
        }.getOrNull()?.let(::parseProcStatCpuLine)
        val sysPct = computeSystemCpuUsagePct(prevSysCpu, sysSample)
        if (sysSample != null) prevSysCpu = sysSample

        val procTicks = runCatching {
            File("/proc/self/stat").readText()
        }.getOrNull()?.let(::parseProcSelfStatTicks)
        val procSample = procTicks?.let { ProcSelfCpuSample(it, nowMs) }
        val appPct = computeProcessCpuUsagePct(prevProcCpu, procSample, cores)
        if (procSample != null) prevProcCpu = procSample

        val freqMhz = readCpuFreqMhz()
        val tempC = readCpuThermalCelsius()

        val usageText = when {
            sysPct != null && appPct != null -> "系统 ${sysPct}% · 应用 ${appPct}%"
            sysPct != null -> "系统 ${sysPct}%"
            appPct != null -> "应用 ${appPct}%"
            else -> "采样中"
        }
        val freqText = freqMhz?.let { String.format(Locale.US, "%.2f GHz", it / 1_000.0) }
        val tempText = tempC?.let { String.format(Locale.US, "%.1f°C", it) }
        return listOfNotNull(
            "${cores}核 $staticCpuHardware",
            freqText,
            usageText,
            tempText,
        ).joinToString(" · ")
    }

    private fun readCpuFreqMhz(): Int? {
        val paths = listOf(
            "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq",
            "/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq",
        )
        for (p in paths) {
            val khz = runCatching { File(p).readText().trim().toLongOrNull() }.getOrNull()
            if (khz != null && khz > 100_000L) {
                return (khz / 1_000L).toInt()
            }
        }
        return null
    }

    private fun readCpuThermalCelsius(): Double? {
        val candidates = listOf(
            "/sys/class/thermal/thermal_zone0/temp",
            "/sys/class/thermal/thermal_zone1/temp",
        )
        for (p in candidates) {
            val raw = runCatching { File(p).readText().trim().toDoubleOrNull() }.getOrNull() ?: continue
            val c = if (raw > 200.0) raw / 1_000.0 else raw
            if (c in 15.0..115.0) return c
        }
        return null
    }

    private fun buildMemoryLine(): String {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val mi = ActivityManager.MemoryInfo()
        val hasSys = runCatching {
            am?.getMemoryInfo(mi)
            mi.totalMem > 0L
        }.getOrDefault(false)

        val rt = Runtime.getRuntime()
        val jvmMb = (rt.totalMemory() - rt.freeMemory()) / (1024L * 1024L)
        val nativeMb = Debug.getNativeHeapAllocatedSize() / (1024L * 1024L)

        return if (hasSys) {
            val totalMb = mi.totalMem / (1024L * 1024L)
            val availMb = mi.availMem / (1024L * 1024L)
            val usedMb = (totalMb - availMb).coerceAtLeast(0L)
            val pct = ((usedMb.toDouble() / totalMb.coerceAtLeast(1L).toDouble()) * 100.0).roundToInt()
            "系统 ${usedMb}/${totalMb} MB (${pct}%) · 可用 ${availMb} MB · 应用 ${jvmMb + nativeMb} MB"
        } else {
            "应用 JVM ${jvmMb} MB · Native ${nativeMb} MB"
        }
    }

    private fun queryHardwareDecoderInventory(): String {
        val infos = runCatching { MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos }.getOrNull()
            ?: return "未知"
        val targets = listOf(
            MediaFormat.MIMETYPE_VIDEO_HEVC to "H.265",
            MediaFormat.MIMETYPE_VIDEO_AVC to "H.264",
        )
        val entries = mutableListOf<String>()
        for ((mime, label) in targets) {
            var bestDesc: String? = null
            var bestArea = 0L
            for (info in infos) {
                if (info.isEncoder) continue
                val lower = info.name.lowercase(Locale.US)
                if (
                    lower.startsWith("omx.google.") ||
                    lower.startsWith("c2.android.") ||
                    lower.contains(".sw.") ||
                    lower.contains("ffmpeg")
                ) {
                    continue
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && info.isSoftwareOnly) continue
                if (info.supportedTypes.none { it.equals(mime, ignoreCase = true) }) continue
                val vc = runCatching { info.getCapabilitiesForType(mime)?.videoCapabilities }.getOrNull() ?: continue
                val maxW = vc.supportedWidths.upper
                val maxH = vc.supportedHeights.upper
                val area = maxW.toLong() * maxH.toLong()
                if (area > bestArea) {
                    bestArea = area
                    val tier = when {
                        maxOf(maxW, maxH) >= 3840 && minOf(maxW, maxH) >= 2160 -> "4K"
                        maxOf(maxW, maxH) >= 1920 && minOf(maxW, maxH) >= 1080 -> "1080p"
                        else -> "${maxW}x${maxH}"
                    }
                    val fps = runCatching {
                        if (tier == "4K" && vc.isSizeSupported(3840, 2160)) {
                            vc.getSupportedFrameRatesFor(3840, 2160).upper.toInt()
                        } else if (vc.isSizeSupported(1920, 1080)) {
                            vc.getSupportedFrameRatesFor(1920, 1080).upper.toInt()
                        } else {
                            vc.supportedFrameRates.upper.toInt()
                        }
                    }.getOrDefault(60)
                    bestDesc = "$label $tier@${fps} (${info.name})"
                }
            }
            if (bestDesc != null) entries += bestDesc
        }
        return if (entries.isEmpty()) "无硬件视频解码器" else entries.joinToString(" · ")
    }
}

/**
 * Semi-transparent black-background, crisp white-text Performance & Parameters Diagnostics HUD
 * pinned to the top-left corner (`Alignment.TopStart`), toggled via Web Admin → 系统运维
 * (default OFF). Non-focusable so TV D-pad controls are unaffected.
 */
@Composable
fun DiagnosticsHudOverlay(
    snapshot: TvDiagnosticsSnapshot?,
    session: CastSessionSnapshot,
    visible: Boolean,
    modifier: Modifier = Modifier,
) {
    val screen = LocalDensity.current
    val hud = remember(screen.density, screen.fontScale) { diagnosticsHudDensity(screen) }
    CompositionLocalProvider(LocalDensity provides hud) {
        DiagnosticsHudPanel(snapshot, session, visible, modifier)
    }
}

// Measure both dp and sp at the target size, keeping the user's font scale.
internal fun diagnosticsHudDensity(screen: Density): Density =
    Density(screen.density * 0.70f, screen.fontScale)

@Composable
private fun DiagnosticsHudPanel(
    snapshot: TvDiagnosticsSnapshot?,
    session: CastSessionSnapshot,
    visible: Boolean,
    modifier: Modifier,
) {
    AnimatedVisibility(
        visible = visible && snapshot != null,
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = modifier.padding(top = 16.dp, start = 16.dp),
    ) {
        val data = snapshot ?: return@AnimatedVisibility
        Column(
            modifier = Modifier
                .widthIn(min = 340.dp, max = 560.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(Color(0xBF000000))
                .border(1.dp, Color(0x33FFFFFF), RoundedCornerShape(10.dp))
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(Color(data.networkQualityTier.badgeColorHex)),
                )
                Text(
                    text = "QuickScreen 性能与链路调试",
                    color = Color.White,
                    fontSize = 11.5.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            HudRow(label = "TV分辨", value = data.tvResolutionLine, maxLines = 3)
            HudRow(label = "设备型号", value = data.tvModelLine)
            HudRow(label = "系统版本", value = data.androidVersionLine)
            HudRow(label = "网络与IP", value = data.networkLine)
            HudRow(label = "投屏发现", value = data.discoveryLine, maxLines = 2)
            HudRow(label = "CPU信息", value = data.cpuLine)
            HudRow(label = "内存信息", value = data.memoryLine)
            HudRow(label = "硬件解码", value = data.hwDecodersLine, maxLines = 2)

            Box(
                modifier = Modifier
                    .padding(vertical = 2.dp)
                    .size(width = 520.dp, height = 1.dp)
                    .background(Color(0x28FFFFFF)),
            )

            HudRow(label = "投屏状态", value = data.castHeaderLine, highlight = data.isCasting)
            data.videoStreamLine?.let { HudRow(label = "传入流", value = it, maxLines = if ('\n' in it) 4 else 2) }
            data.videoTracksLine?.let { HudRow(label = "源→可用", value = it, maxLines = 3) }
            data.startupLine?.let { HudRow(label = "起播 ms", value = it, maxLines = 4) }
            data.bitrateBandwidthLine?.let { HudRow(label = "码率带宽", value = it) }
            data.directMedia?.rows(session, visible)?.forEach { (label, text) ->
                HudRow(label = label, value = text, maxLines = Int.MAX_VALUE)
            }
            data.audioRows.forEach { (label, text) -> HudRow(label = label, value = text, maxLines = 2) }
            data.networkQualityLatencyLine?.let { HudRow(label = "质量延迟", value = it) }
            data.extraDetailLine?.let { HudRow(label = "传输统计", value = it) }
        }
    }
}

@Composable
private fun HudRow(
    label: String,
    value: String,
    highlight: Boolean = false,
    maxLines: Int = 2,
) {
    Row(
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Text(
            text = "$label:",
            color = Color(0xFF94A3B8),
            fontSize = 10.5.sp,
            lineHeight = 14.sp,
            fontFamily = FontFamily.Monospace,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
        )
        Text(
            text = value,
            color = if (highlight) Color(0xFF86EFAC) else Color.White,
            fontSize = 10.5.sp,
            lineHeight = 14.sp,
            fontFamily = FontFamily.Monospace,
            maxLines = maxLines,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

internal fun formatDisplayDiagnostics(
    uiState: QuickScreenUiState,
    width: Int,
    height: Int,
    density: Float,
): String = (if (uiState.glWallpaper || uiState.wallpaperHdrOutput != null) {
    "${uiState.formattedDisplayResolution}\n壁纸 GL ${if (uiState.glWallpaper) "3840×2160" else "1920×1080"} · 文字 ${width}×${height}"
} else if (uiState.uhdStandby) {
    // A frame commit verifies render size. Only the system compositor knows the final path.
    "${uiState.formattedDisplayResolution}\n待机渲染 3840×2160 · 系统窗口 ${width}×${height}"
} else {
    String.format(
        Locale.US,
        "%s (UI %dx%d · %.1fx)",
        uiState.formattedDisplayResolution,
        maxOf(width, height),
        minOf(width, height),
        density,
    )
}) + (uiState.decodedWallpaper?.let { (w, h) ->
    val source = uiState.wallpaperSource?.let { " · $it → JPEG sRGB" }.orEmpty()
    val output = uiState.wallpaperHdrOutput ?: "SDR"
    val details = if (source.isNotEmpty() || uiState.wallpaperHdrOutput != null) "$source · $output" else ""
    "\n壁纸解码 ${w}×$h$details"
} ?: "")
