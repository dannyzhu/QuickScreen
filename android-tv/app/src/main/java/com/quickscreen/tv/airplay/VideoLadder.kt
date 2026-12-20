@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import androidx.media3.common.MimeTypes
import java.util.Locale
import kotlin.math.roundToInt

internal data class VideoVariant(
    val mime: String?, val width: Int, val height: Int, val supported: Boolean,
    val hardware: Boolean = true, val fps: Float = -1f, val hdr: Boolean = false,
    val average: Int = -1, val peak: Int = -1,
) {
    val pixels get() = width.toLong() * height
    val cadence get() = if (fps.isFinite() && fps > 0) fps.roundToInt() else 0
    val label get() = videoLabels[mime] ?: mime?.substringAfter('/') ?: "未知"
    fun description(): String = buildString {
        append("$label ${height}p")
        if (cadence > 0) append("@$cadence")
        if (hdr) append(" HDR")
        if (!hardware) append(" 软解")
        if (average > 0 || peak > 0) {
            append(if (average > 0) " 均" else " 峰")
            append(String.format(Locale.US, "%.2fM", (if (average > 0) average else peak) / 1e6))
        }
    }
}

internal data class VideoChoice(
    val best: VideoVariant?, val summary: String, val reason: String,
) {
    val preferred get() = best?.mime
}

internal fun videoLimits(width: Int, height: Int, strictAvc: Boolean, software: Boolean): VideoLimits {
    val cap = when {
        software -> 1280 to 720
        strictAvc -> 1920 to 1080
        else -> 3840 to 2160
    }
    return VideoLimits(width.coerceIn(1, cap.first), height.coerceIn(1, cap.second))
}

private val videoLabels = linkedMapOf(
    MimeTypes.VIDEO_H264 to "H.264", MimeTypes.VIDEO_H265 to "H.265",
    MimeTypes.VIDEO_VP9 to "VP9", MimeTypes.VIDEO_AV1 to "AV1",
)
private val efficiency = listOf(MimeTypes.VIDEO_H264, MimeTypes.VIDEO_VP9, MimeTypes.VIDEO_H265, MimeTypes.VIDEO_AV1)

internal data class VideoLimits(val width: Int, val height: Int) {
    fun allows(track: VideoVariant) = track.supported && track.width in 1..width &&
        track.height in 1..height && track.mime != null

    fun choose(tracks: List<VideoVariant>): VideoChoice {
        val candidates = tracks.filter(::allows)
        // Compare the highest rendition of each codec. Do not reward a codec for
        // offering an extra, heavily compressed rendition of the same resolution.
        val top = candidates.groupBy { it.mime }.values.map { group ->
            group.maxWith(compareBy<VideoVariant> { it.hardware }.thenBy { it.pixels }
                .thenBy { it.cadence }.thenBy { it.hdr }.thenBy { maxOf(it.average, it.peak) })
        }
        var peers = top
        var reason = "可用轨道"
        fun rank(label: String, score: (VideoVariant) -> Long) {
            val max = peers.maxOfOrNull(score) ?: return
            val shortlist = peers.filter { score(it) == max }
            if (shortlist.size < peers.size) reason = label
            peers = shortlist
        }
        rank("硬解优先") { if (it.hardware) 1 else 0 }
        rank("分辨率优先") { it.pixels }
        rank("帧率优先") { it.cadence.toLong() }
        rank("HDR 优先") { if (it.hdr) 1 else 0 }
        // HLS BANDWIDTH is a peak. Only compare like-for-like metrics.
        if (peers.map { it.width to it.height }.distinct().size == 1) {
            if (peers.all { it.average > 0 }) rank("平均码率更低") { -it.average.toLong() }
            else if (peers.all { it.peak > 0 }) rank("峰值码率更低") { -it.peak.toLong() }
        }
        rank("编码优先级") { efficiency.indexOf(it.mime).toLong() }
        val best = peers.firstOrNull()
        val summary = videoLabels.mapNotNull { (mime, label) ->
            val offered = tracks.filter { it.mime == mime }.maxOfOrNull { it.height } ?: return@mapNotNull null
            val playable = top.firstOrNull { it.mime == mime }
            when {
                offered <= 0 -> "$label 未知"
                playable == null -> "$label ${offered}p→无"
                playable.height == offered -> playable.description()
                else -> "$label ${offered}p→${playable.height}p"
            }
        }.joinToString(" · ")
        return VideoChoice(best, summary, reason)
    }
}

internal fun useUhdVideoSurface(
    model: String, sdk: Int, width: Int, height: Int, uiWidth: Int, uiHeight: Int,
    fallback: Boolean, software: Boolean,
): Boolean = model == "BRAVIA 4K AE2" && sdk >= 34 &&
    width == 3840 && height == 2160 && uiWidth == 1920 && uiHeight == 1080 &&
    !fallback && !software

// Fire OS 6 needs a minimal MediaFormat. Allow the decoder to reserve a larger
// output only for adaptive, non-secure video ladders on this model.
internal fun useAdaptiveMtkSurface(
    model: String, codec: String, adaptive: Boolean, multipleSizes: Boolean, fallback: Boolean,
): Boolean = model == "AFTMM" && adaptive && multipleSizes && !fallback &&
    (codec.equals("OMX.MTK.VIDEO.DECODER.AVC", ignoreCase = true) ||
        codec.equals("OMX.MTK.VIDEO.DECODER.HEVC", ignoreCase = true))

internal fun VideoLimits.afterFailure(tracks: List<VideoVariant>, failed: Set<String>): VideoChoice =
    choose(tracks.map { if (it.mime in failed) it.copy(supported = false) else it })

internal fun failedDecoderSummary(failed: Set<String>): String =
    failed.joinToString("/") { videoLabels[it] ?: "视频" } + " 解码失败"

internal enum class PlaybackRecovery { RETRY_AUDIO, RETRY_NETWORK, SWITCH_VIDEO, STOP, DEFAULT }

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun recoveryFor(
    mime: String?, decoderError: Boolean, networkError: Boolean, retryUsed: Boolean,
    failed: Set<String>, alternativeAvailable: Boolean,
): PlaybackRecovery = when {
    networkError -> if (retryUsed) PlaybackRecovery.STOP else PlaybackRecovery.RETRY_NETWORK
    !decoderError -> PlaybackRecovery.DEFAULT
    mime?.startsWith("audio/") == true -> if (retryUsed) PlaybackRecovery.STOP else PlaybackRecovery.RETRY_AUDIO
    mime?.startsWith("video/") != true -> PlaybackRecovery.DEFAULT
    mime in failed -> PlaybackRecovery.STOP
    alternativeAvailable -> PlaybackRecovery.SWITCH_VIDEO
    failed.isNotEmpty() || mime == MimeTypes.VIDEO_VP9 -> PlaybackRecovery.STOP
    else -> PlaybackRecovery.DEFAULT
}
