package com.quickscreen.tv.airplay

import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ForwardingRenderer
import androidx.media3.exoplayer.RendererConfiguration
import androidx.media3.exoplayer.hls.playlist.DefaultHlsPlaylistParserFactory
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistParserFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.SampleStream
import androidx.media3.exoplayer.upstream.ParsingLoadable
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer

private val rangeAttr = Regex("""(?:^|,)\s*VIDEO-RANGE\s*=\s*(PQ|HLG)\s*(?:,|$)""", RegexOption.IGNORE_CASE)

// Media3 1.5.1 numbers variants in stream-tag order, including trick-play entries.
internal fun hdrVariantIds(tags: List<String>): Set<String> = tags.asSequence()
    .filter { it.startsWith("#EXT-X-STREAM-INF:") || it.startsWith("#EXT-X-I-FRAME-STREAM-INF:") }
    .mapIndexedNotNull { index, tag ->
        index.toString().takeIf { rangeAttr.containsMatchIn(tag.substringAfter(':')) }
    }.toSet()

@androidx.annotation.OptIn(UnstableApi::class)
internal fun needsNativeHdr(transfer: Int?, mime: String?, codecs: String?): Boolean {
    if (mime == MimeTypes.VIDEO_DOLBY_VISION) return true
    if (transfer != null && transfer != Format.NO_VALUE) {
        return transfer == C.COLOR_TRANSFER_ST2084 || transfer == C.COLOR_TRANSFER_HLG
    }
    // The optional transfer field is distinct from bit depth and primaries.
    return codecs.orEmpty().split(',').any {
        val fields = it.trim().split('.')
        val index = when (fields.first().lowercase()) {
            "vp09" -> 6
            "av01" -> 7
            else -> return@any false
        }
        when (fields.getOrNull(index)?.toIntOrNull()) {
            16, 18 -> true
            else -> false
        }
    }
}

@androidx.annotation.OptIn(UnstableApi::class)
internal class HdrOutput(
    private val onNative: (() -> Unit)?,
    private val delegate: HlsPlaylistParserFactory = DefaultHlsPlaylistParserFactory(),
    private val failedVariants: Set<String> = emptySet(),
) : HlsPlaylistParserFactory by delegate {
    val inspectSamples get() = onNative != null
    @Volatile var hasUhd = false
    @Volatile var effectsActive = false
        private set
    fun isHdr(format: Format) = format.id in hdrIds ||
        needsNativeHdr(format.colorInfo?.colorTransfer, format.sampleMimeType, format.codecs)

    @Volatile private var hdrIds = emptySet<String>()

    override fun createPlaylistParser(): ParsingLoadable.Parser<HlsPlaylist> {
        val parser = delegate.createPlaylistParser()
        return ParsingLoadable.Parser { uri, input ->
            val master = parser.parse(uri, input)
            hdrIds = if (master is HlsMultivariantPlaylist) hdrVariantIds(master.tags) else emptySet()
            if (master !is HlsMultivariantPlaylist || failedVariants.isEmpty()) return@Parser master
            val kept = master.variants.filterNot { it.format.id in failedVariants }
            if (kept.isEmpty()) return@Parser master
            // Preserve original IDs/VIDEO-RANGE associations and all non-video renditions.
            HlsMultivariantPlaylist(
                master.baseUri, master.tags, kept, master.videos, master.audios, master.subtitles,
                master.closedCaptions, master.muxedAudioFormat, master.muxedCaptionFormats,
                master.hasIndependentSegments, master.variableDefinitions, master.sessionKeyDrmInitData,
            )
        }
    }

    // MediaCodecVideoRenderer constructs its effects sink in onEnabled. Decide on
    // the playback thread immediately before that, using only the selected ladder.
    fun wrap(video: MediaCodecVideoRenderer) = object : ForwardingRenderer(video) {
        private var decided = false
        override fun enable(
            configuration: RendererConfiguration, formats: Array<out Format>, stream: SampleStream,
            positionUs: Long, joining: Boolean, mayRenderStartOfStream: Boolean,
            startPositionUs: Long, offsetUs: Long, mediaPeriodId: MediaSource.MediaPeriodId,
        ) {
            if (!decided) {
                val hdr = formats.any(::isHdr)
                effectsActive = needsUhdEffects(hasUhd, hdr)
                if (effectsActive) video.setVideoEffects(emptyList()) else onNative?.invoke()
                val path = when {
                    hdr -> "native HDR"
                    effectsActive -> "UHD RGB"
                    else -> "native SDR"
                }
                Log.i("AirPlayVideoPlayer", "Video output: $path")
                decided = true
            }
            super.enable(configuration, formats, stream, positionUs, joining, mayRenderStartOfStream,
                startPositionUs, offsetUs, mediaPeriodId)
        }
    }
}

internal fun needsUhdEffects(hasUhd: Boolean, hdr: Boolean) = hasUhd && !hdr

// Media3 1.5.1 may empty VideoFrameRenderControl's timestamp queue while deciding
// whether to drop its head. Only the effects sink has this reentrant flush path.
internal fun allowKeyframeDrop(effectsActive: Boolean, requested: Boolean) = requested && !effectsActive

internal fun isVideoQueueFailure(error: Throwable): Boolean =
    generateSequence(error) { it.cause }.take(8).any { cause ->
        cause is NoSuchElementException && cause.stackTrace.any {
            it.className == "androidx.media3.exoplayer.video.VideoFrameRenderControl" &&
                it.methodName in setOf("dropFrame", "renderFrame")
        }
    }
