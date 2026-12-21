package com.quickscreen.tv.ui

import com.quickscreen.tv.coordinator.CastSessionSnapshot
import com.quickscreen.tv.coordinator.CastState
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import java.net.URI

// Only numeric SocketAddr literals from the core. Do not resolve DNS, display a URI,
// or substitute the client/control socket for absent media endpoints.
private fun socketAddress(raw: String?): String? {
    if (raw == null || raw.length !in 5..72) return null
    val port = raw.substringAfterLast(':', "")
    if (port.toIntOrNull()?.takeIf { it in 1..65535 }?.toString() != port) return null
    val host = raw.substringBeforeLast(':')
    if (host.startsWith('[') && host.endsWith(']')) {
        val inside = host.substring(1, host.lastIndex)
        val ip = inside.substringBefore('%')
        if (':' !in ip || ip.any { it !in "0123456789abcdefABCDEF:." }) return null
        if (ip.all { it in ":0." }) return null
        if ('%' in inside && inside.substringAfter('%').toUIntOrNull()?.toString() != inside.substringAfter('%')) return null
        if (runCatching { URI("http://[$ip]/").host }.getOrNull() == null) return null
    } else {
        val parts = host.split('.')
        if (host == "0.0.0.0" || parts.size != 4) return null
        if (parts.any { part -> part.toIntOrNull()?.takeIf { it in 0..255 }?.toString() != part }) return null
    }
    return raw
}

internal class DirectMediaStats(json: JsonObject) {
    private fun JsonObject.text(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull
    private fun JsonObject.positive(key: String) = (this[key] as? JsonPrimitive)?.intOrNull?.takeIf { it > 0 }
    val quality = when (json.text("video_quality")) {
        "smooth" -> "流畅"
        "hd" -> "高清"
        "original" -> "超清原画"
        else -> "未知"
    }
    val mode = when (json.text("video_bitrate_mode")) {
        "abr" -> "ABR"
        "cbr" -> "CBR"
        "vbr" -> "VBR"
        else -> "模式未知"
    }
    val fps = json.positive("video_fps")
    val target = json.positive("video_target_kbps")
    val initial = json.positive("video_limit_kbps")
    val videoSender = socketAddress(json.text("video_sender"))
    val videoReceiver = socketAddress(json.text("video_receiver"))
    val audioSender = socketAddress(json.text("audio_sender"))
    val audioReceiver = socketAddress(json.text("audio_receiver"))
}

// Samples are polled once a second. Check the live Compose session on every render,
// including the exit animation, so an old connection cannot leak into standby.
class DirectMediaHud internal constructor(session: CastSessionSnapshot, stats: QsdReceiverStats?) {
    private val id = session.sessionId?.takeIf { session.state == CastState.CASTING_QSD && it.isNotBlank() }
    private val generation = session.mediaGeneration
    private val audioEnabled = session.audioEnabled
    private val matches = stats?.sessionId == id
    private val media = stats?.media?.takeIf { matches }
    private val video = when (stats?.transport?.takeIf { matches }) {
        "udp" -> "UDP"
        "tcp_fallback" -> "TCP/TLS"
        else -> "未知"
    }
    private val audio = when (stats?.audio?.transport?.takeIf { matches }) {
        "udp" -> "UDP"
        "tls" -> "TCP/TLS"
        "shared" -> video
        else -> "未知"
    }

    private fun link(transport: String, sender: String?, receiver: String?): String {
        val source = "$transport · 源 ${sender ?: "未知"}"
        val destination = "→ 目的 ${receiver ?: "未知"}"
        return source + (if (source.length + destination.length > 60) "\n" else " ") + destination
    }

    internal fun rows(live: CastSessionSnapshot, visible: Boolean): List<Pair<String, String>> {
        if (!visible || live.state != CastState.CASTING_QSD || id == null ||
            live.sessionId != id || live.mediaGeneration != generation) return emptyList()
        return buildList {
            val profile = listOfNotNull(
                media?.quality ?: "未知",
                media?.mode ?: "模式未知",
                media?.fps?.let { "$it fps" },
                media?.target?.let { "目标 ${formatMbps(it / 1000.0)}" } ?: "目标未知",
                media?.initial?.let { "初始协商 ${formatMbps(it / 1000.0)}" },
            )
            add("视频档位" to profile.joinToString(" · "))
            add("视频链路" to link(video, media?.videoSender, media?.videoReceiver))
            if (audioEnabled && live.audioEnabled) {
                add("音频链路" to link(audio, media?.audioSender, media?.audioReceiver))
            }
        }
    }
}

internal class DirectVideoRate {
    private data class Sample(val id: String, val generation: Long, val bytes: Long, val timeMs: Long)
    private var previous: Sample? = null

    fun sample(session: CastSessionSnapshot, stats: QsdReceiverStats?, nowMs: Long): String {
        val old = previous
        val current = stats?.takeIf {
            session.state == CastState.CASTING_QSD && it.sessionId == session.sessionId && it.rxVideoBytes >= 0
        }?.let { Sample(it.sessionId, session.mediaGeneration, it.rxVideoBytes, nowMs) }
        previous = current
        if (old == null || current == null || old.id != current.id || current.generation != old.generation ||
            nowMs <= old.timeMs || current.bytes < old.bytes) return "采样中"
        return formatMbps(computeBitrateMbps(current.bytes - old.bytes, nowMs - old.timeMs))
    }
}
