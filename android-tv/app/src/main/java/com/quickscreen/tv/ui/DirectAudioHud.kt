package com.quickscreen.tv.ui

import com.quickscreen.tv.media.DirectAudioSnapshot
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import java.util.Locale
import kotlin.math.abs

internal class DirectAudioNetwork(json: JsonObject) {
    private fun JsonObject.count(key: String) = (this[key] as? JsonPrimitive)?.longOrNull?.takeIf { it >= 0 }
    val transport = (json["audio_transport"] as? JsonPrimitive)?.contentOrNull
    val codec = (json["audio_codec"] as? JsonPrimitive)?.contentOrNull
    val sampleRate = json.count("audio_sample_rate")
    val targetKbps = json.count("audio_target_kbps")?.takeIf { it in 1..1536 }
    val bytes = json.count("rx_audio_wire_bytes")
    val frames = json.count("rx_audio_wire_frames")
    val decodeErrors = json.count("audio_decode_errors")
    val decodeUs = json.count("audio_decode_us")
    val gaps = json.count("audio_gaps")
    val late = json.count("rx_audio_late")
    val reordered = json.count("rx_audio_reordered")
    val plc = json.count("rx_audio_plc")
    val jitterUs = json.count("audio_jitter_us")
    val reorderMs = json.count("audio_jitter_buffer_ms")
}

internal class DirectAudioHud {
    private data class Counters(val id: String, val bytes: Long, val frames: Long, val atMs: Long)
    private var previous: Counters? = null

    fun reset() { previous = null }

    fun rows(
        stats: QsdReceiverStats?,
        output: DirectAudioSnapshot?,
        audioAheadMs: Long?,
        nowMs: Long,
    ): List<Pair<String, String>> {
        val audio = stats?.audio
        val legacy = stats != null && audio?.codec == null && audio?.transport == null
        val udp = stats?.transport == "udp"
        val channel = when (audio?.transport) {
            "udp" -> "独立 UDP"
            "tls" -> "独立 TLS"
            "shared" -> if (udp) "共享 UDP" else "共享通道"
            null -> if (legacy) "旧版 · 通道未知" else "通道未知"
            else -> "通道未知"
        }
        val codec = when (audio?.codec) {
            "opus" -> "Opus"
            "pcm16" -> "PCM16"
            else -> if (legacy) "PCM16" else "编码未知"
        }
        val tier = when (audio?.sampleRate) {
            16_000L -> "16 kHz"
            24_000L -> "24 kHz"
            32_000L -> "32 kHz（等效）"
            48_000L -> "48 kHz"
            else -> if (legacy || audio?.codec == "pcm16") "48 kHz" else "-- kHz"
        }
        val bitrateMode = when (codec) {
            "Opus" -> "受限 VBR"
            "PCM16" -> "CBR"
            else -> "模式未知"
        }
        val target = audio?.targetKbps?.let { "目标 $it kbps" } ?: "目标未知"
        // Legacy cores only delivered uncompressed PCM. Never substitute the
        // decoded byte count for a missing compressed payload counter.
        val bytes = if (legacy) stats?.rxAudioBytes else audio?.bytes
        val frames = if (legacy) stats?.rxAudioFrames else audio?.frames
        val old = previous
        previous = if (stats != null && bytes != null && frames != null) {
            Counters(stats.sessionId, bytes, frames, nowMs)
        } else null
        val rate = if (old != null && old.id == stats?.sessionId && bytes != null && frames != null &&
            bytes >= old.bytes && frames >= old.frames && nowMs > old.atMs) {
            val delta = nowMs - old.atMs
            String.format(Locale.US, "实收 %.0f kbps · %.0f 包/s",
                (bytes - old.bytes) * 8.0 / delta, (frames - old.frames) * 1000.0 / delta)
        } else "采样中"
        val state = when {
            output == null -> "输出未就绪"
            output.muted -> "已静音"
            output.buffering -> "预缓冲"
            output.ageMs == null -> "等待首包"
            output.ageMs > 500 -> "音频中断"
            output.positionMs == null -> "等待播放头"
            !output.signal -> "输入近静音"
            else -> "播放中"
        }
        val sync = when {
            audioAheadMs == null || output?.positionMs == null || output.muted || (output.ageMs ?: 501) > 500 -> "音画 --"
            audioAheadMs == 0L -> "音画约 0 ms"
            audioAheadMs > 0 -> "画面落后约 $audioAheadMs ms"
            else -> "画面领先约 ${abs(audioAheadMs)} ms"
        }
        val mode = if (output?.fallback == true) "（兼容）" else ""
        return buildList {
            add("声音通道" to "$channel · $codec · $tier 双声道 · $bitrateMode")
            add("声音码率" to "$target · $rate")
            add("声音播放" to "$state$mode · 缓冲 ${output?.queuedMs ?: "--"} ms · $sync · 解码 ${formatMs(audio?.decodeUs?.div(1000.0))}")
            if (output != null) {
                val speed = when {
                    output.fixedRate -> "固定 1×"
                    output.speed > 1f -> String.format(Locale.US, "保调 %.2f×", output.speed)
                    else -> "原速 1×"
                }
                add("动态缓冲" to "波动 ${formatMs(output.jitterMs)} · 队列 ${output.pendingMs} ms · 目标 ${output.targetMs} ms · $speed")
            }
            if (audio?.transport == "udp") {
                add("音频 UDP" to "抖动 ${formatMs(audio.jitterUs?.div(1000.0))} · 乱序上限 ${audio.reorderMs ?: "--"} ms · 迟到 ${audio.late ?: "--"} · 重排 ${audio.reordered ?: "--"} · PLC ${audio.plc ?: "--"}")
            }
            add("声音异常" to "序号间断 ${audio?.gaps ?: "--"} · 解码失败 ${audio?.decodeErrors ?: "--"} · 欠载 ${output?.underruns ?: "--"} · 写入失败 ${output?.writeErrors ?: "--"}")
        }
    }
}
