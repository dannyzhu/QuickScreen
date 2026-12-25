package com.quickscreen.tv.airplay

import android.annotation.SuppressLint
import android.content.Context
import android.media.MediaCrypto
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.SystemClock
import android.view.SurfaceView
import android.util.Log
import android.view.KeyEvent
import androidx.annotation.OptIn
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.hls.DefaultHlsExtractorFactory
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import java.nio.ByteBuffer
import java.util.Locale
import kotlin.math.abs

/**
 * Default MPEG-TS payload reader flags for AirPlay HLS / TS extraction.
 *
 * YouTube HLS MPEG-TS streams already carry Access Unit Delimiters (`AUD`, NAL type 9) plus
 * trailing `SEI` (NAL type 6). Enabling `FLAG_DETECT_ACCESS_UNITS` causes Media3's `H264Reader`
 * to split every frame into a standalone 6-byte `AUD`-only buffer plus a VCL slice buffer, which
 * stalls `OMX.MTK.VIDEO.DECODER.AVC` on Fire OS 6 (MT8695) after Frame 1.
 */
internal fun defaultTsPayloadReaderFlags(): Int = 0

internal fun shouldDisableSeamlessCodecAdaptation(codecName: String): Boolean =
    codecName.trim().startsWith("OMX.MTK.", ignoreCase = true)

internal fun shouldUseSetOutputSurfaceWorkaround(codecName: String): Boolean =
    shouldDisableSeamlessCodecAdaptation(codecName)

internal fun selectSoftwareSafeVideoTrackIndices(trackDimensions: List<Pair<Int, Int>>): List<Int> {
    val preferred = mutableListOf<Int>()
    val mod16UpTo720 = mutableListOf<Int>()
    val mod16Any = mutableListOf<Int>()
    trackDimensions.forEachIndexed { index, (w, h) ->
        if (w > 0 && h > 0 && w % 16 == 0) {
            mod16Any += index
            if (h <= 720) {
                mod16UpTo720 += index
                if (h in 360..720) {
                    preferred += index
                }
            }
        }
    }
    return when {
        preferred.isNotEmpty() -> preferred
        mod16UpTo720.isNotEmpty() -> mod16UpTo720
        else -> mod16Any
    }
}

internal fun hasPostFirstFrameVideoFreeze(
    positionAdvanceMs: Long,
    renderedFrameDelta: Int,
): Boolean = positionAdvanceMs >= 4_500L && renderedFrameDelta <= 0

internal fun canReuseVideoDecoderOnFormatChange(
    codecName: String,
    oldWidth: Int,
    oldHeight: Int,
    oldCodecs: String?,
    newWidth: Int,
    newHeight: Int,
    newCodecs: String?,
): Boolean = if (shouldDisableSeamlessCodecAdaptation(codecName)) {
    oldWidth == newWidth && oldHeight == newHeight && oldCodecs == newCodecs
} else {
    true
}

internal fun computeEffectiveAirPlayRate(
    playWhenReady: Boolean,
    isPlaying: Boolean,
    isBuffering: Boolean,
): Float = if (isPlaying || (playWhenReady && isBuffering)) 1.0f else 0.0f

data class VideoPlaybackStateReport(
    val playWhenReady: Boolean,
    val isPlaying: Boolean,
    val isReady: Boolean,
    val isBuffering: Boolean,
    val positionMs: Long,
    val durationMs: Long,
    val speed: Float = 1f,
)

// AirPlay's playlist may use an HTTP relay even when media segments come from HTTPS.
// Keep only whitelisted protocol labels, never a URL, host, query or control port.
@OptIn(UnstableApi::class)
internal class PlaybackTransport : AnalyticsListener {
    private var requested: String? = null
    private var received: String? = null

    override fun onLoadStarted(
        eventTime: AnalyticsListener.EventTime, loadEventInfo: LoadEventInfo, mediaLoadData: MediaLoadData,
    ) = record(mediaLoadData.dataType, mediaLoadData.trackType, loadEventInfo.uri.scheme, completed = false)

    override fun onLoadCompleted(
        eventTime: AnalyticsListener.EventTime, loadEventInfo: LoadEventInfo, mediaLoadData: MediaLoadData,
    ) = record(mediaLoadData.dataType, mediaLoadData.trackType, loadEventInfo.uri.scheme, completed = true)

    fun record(dataType: Int, trackType: Int, scheme: String?, completed: Boolean) {
        if (dataType != C.DATA_TYPE_MEDIA || trackType == C.TRACK_TYPE_TEXT) return
        val protocol = when (scheme?.lowercase(Locale.US)) {
            "http" -> "HTTP"
            "https" -> "HTTPS"
            else -> return
        }
        if (completed) received = protocol else requested = protocol
    }

    fun reset() {
        requested = null
        received = null
    }

    fun label(mime: String?): String {
        val source = when (mime) {
            MimeTypes.APPLICATION_M3U8 -> "HLS · "
            MimeTypes.APPLICATION_MPD -> "DASH · "
            else -> ""
        }
        return source + (received?.let { "媒体响应 $it" } ?: requested?.let { "媒体请求 $it" } ?: "媒体协议未知")
    }
}

data class ExoVideoDiagnostics(
    val decoderName: String? = null,
    val isHardware: Boolean = true,
    val videoCodec: String? = null,
    val width: Int = 0,
    val height: Int = 0,
    val availableVideo: String = "",
    val mediaProtocol: String = "媒体协议未知",
    val startup: String? = null,
    val trackBitrateBps: Int = 0,
    val estimatedBandwidthBps: Long = 0L,
    val outputFps: Double = 0.0,
    val speed: Float = 1f,
    val recentDrops: Int = 0,
    val droppedFrames: Int = 0,
    val avgProcessingOffsetMs: Double? = null,
    val bufferedMs: Long = 0L,
    val isPlaying: Boolean = false,
)

internal fun buildVideoPlaybackStateReport(
    playWhenReady: Boolean,
    isPlaying: Boolean,
    playbackState: Int,
    currentPositionMs: Long,
    durationMs: Long,
    speed: Float = 1f,
): VideoPlaybackStateReport = VideoPlaybackStateReport(
    playWhenReady = playWhenReady,
    isPlaying = isPlaying,
    isReady = playbackState == Player.STATE_READY,
    isBuffering = playbackState == Player.STATE_BUFFERING || playbackState == Player.STATE_IDLE,
    positionMs = currentPositionMs.coerceAtLeast(0L),
    durationMs = durationMs.coerceAtLeast(0L),
    speed = speed,
)

@OptIn(UnstableApi::class)
private class DirectDecoderState(startedMs: Long) {
    val startup = PlaybackStartup(startedMs)
    val outputFrames = java.util.concurrent.atomic.AtomicInteger()
    @Volatile var active: MediaCodecInfo? = null
    @Volatile var adaptiveMtkAttempted: Boolean = false
}

@OptIn(UnstableApi::class)
private fun createAirPlayRenderersFactory(
    context: Context,
    preferSoftwareVideoDecoder: Boolean,
    standardSurface: Boolean,
    decoderState: DirectDecoderState,
    excludedVideoMimes: Set<String>,
    hdrOutput: HdrOutput?,
): DefaultRenderersFactory = object : DefaultRenderersFactory(context) {
    init {
        setEnableDecoderFallback(true)
    }

    override fun buildVideoRenderers(
        context: Context,
        extensionRendererMode: Int,
        mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean,
        eventHandler: Handler,
        eventListener: VideoRendererEventListener,
        allowedVideoJoiningTimeMs: Long,
        out: ArrayList<Renderer>,
    ) {
        val effectiveSelector = MediaCodecSelector { mime, secure, tunneling ->
            if (mime in excludedVideoMimes) {
                emptyList()
            } else {
                val available = mediaCodecSelector.getDecoderInfos(mime, secure, tunneling)
                if (!preferSoftwareVideoDecoder) available else available.sortedBy { info ->
                    if (info.softwareOnly || !info.hardwareAccelerated ||
                        info.name.startsWith("OMX.google.", true) || info.name.startsWith("c2.android.", true)
                    ) 0 else 1
                }
            }
        }

        val videoRenderer = object : MediaCodecVideoRenderer(
            context,
            codecAdapterFactory,
            effectiveSelector,
            allowedVideoJoiningTimeMs,
            enableDecoderFallback,
            eventHandler,
            eventListener,
            MAX_DROPPED_VIDEO_FRAME_COUNT_TO_NOTIFY,
        ) {
            private var configuringLegacyMtkCodec: Boolean = false
            private var useStandardAdaptation = false

            override fun shouldDropBuffersToKeyframe(
                earlyUs: Long, elapsedRealtimeUs: Long, isLastBuffer: Boolean,
            ): Boolean = allowKeyframeDrop(
                hdrOutput?.effectsActive == true,
                super.shouldDropBuffersToKeyframe(earlyUs, elapsedRealtimeUs, isLastBuffer),
            )

            override fun onCodecInitialized(
                name: String, configuration: MediaCodecAdapter.Configuration,
                initializedTimestampMs: Long, initializationDurationMs: Long,
            ) {
                super.onCodecInitialized(name, configuration, initializedTimestampMs, initializationDurationMs)
                decoderState.active = configuration.codecInfo
                decoderState.startup.decoderInitialized(initializationDurationMs)
            }

            override fun onQueueInputBuffer(buffer: DecoderInputBuffer) {
                super.onQueueInputBuffer(buffer)
                if (!decoderState.startup.hasInput && !buffer.isEndOfStream) {
                    decoderState.startup.firstInput(SystemClock.elapsedRealtime())
                }
            }

            override fun processOutputBuffer(
                positionUs: Long, elapsedRealtimeUs: Long, codec: MediaCodecAdapter?, buffer: ByteBuffer?,
                bufferIndex: Int, bufferFlags: Int, sampleCount: Int, presentationTimeUs: Long,
                isDecodeOnlyBuffer: Boolean, isLastBuffer: Boolean, format: Format,
            ): Boolean {
                if (!decoderState.startup.hasOutput && !isDecodeOnlyBuffer) {
                    decoderState.startup.firstOutput(SystemClock.elapsedRealtime())
                }
                return super.processOutputBuffer(
                    positionUs, elapsedRealtimeUs, codec, buffer, bufferIndex, bufferFlags, sampleCount,
                    presentationTimeUs, isDecodeOnlyBuffer, isLastBuffer, format,
                )
            }

            override fun codecNeedsSetOutputSurfaceWorkaround(name: String): Boolean =
                if (shouldUseSetOutputSurfaceWorkaround(name)) {
                    true
                } else {
                    super.codecNeedsSetOutputSurfaceWorkaround(name)
                }

            override fun getMediaCodecConfiguration(
                codecInfo: MediaCodecInfo,
                format: Format,
                crypto: MediaCrypto?,
                codecOperatingRate: Float,
            ): MediaCodecAdapter.Configuration {
                val decoderFormat = format.forVp9Decoder(codecInfo.name, crypto != null || codecInfo.secure)
                val vp9PrivateData = decoderFormat !== format
                if (vp9PrivateData) Log.i("AirPlayVideoPlayer", "VP9 in-band configuration: ${codecInfo.name}")
                configuringLegacyMtkCodec = !vp9PrivateData && shouldDisableSeamlessCodecAdaptation(codecInfo.name)
                val adaptiveMtkCodec = configuringLegacyMtkCodec && useAdaptiveMtkSurface(
                    Build.MODEL, codecInfo.name,
                    codecInfo.adaptive && codecInfo.hardwareAccelerated && crypto == null,
                    streamFormats.any { candidate ->
                        candidate.sampleMimeType == format.sampleMimeType &&
                            candidate.width > 0 && candidate.height > 0 &&
                            (candidate.width != format.width || candidate.height != format.height)
                    },
                    standardSurface || preferSoftwareVideoDecoder,
                )
                useStandardAdaptation = vp9PrivateData || adaptiveMtkCodec
                decoderState.adaptiveMtkAttempted = adaptiveMtkCodec
                return try {
                    super.getMediaCodecConfiguration(codecInfo, decoderFormat, crypto, codecOperatingRate)
                } finally {
                    configuringLegacyMtkCodec = false
                }
            }

            override fun getMediaFormat(
                format: Format,
                codecMimeType: String,
                codecMaxValues: CodecMaxValues,
                codecOperatingRate: Float,
                deviceNeedsNoPostProcessWorkaround: Boolean,
                tunnelingAudioSessionId: Int,
            ): MediaFormat {
                if (configuringLegacyMtkCodec && format.width > 0 && format.height > 0) {
                    val mediaFormat = MediaFormat.createVideoFormat(codecMimeType, format.width, format.height)
                    format.initializationData.forEachIndexed { index, data ->
                        mediaFormat.setByteBuffer("csd-$index", ByteBuffer.wrap(data))
                    }
                    if (format.frameRate > 0f && format.frameRate != Format.NO_VALUE.toFloat()) {
                        mediaFormat.setFloat(MediaFormat.KEY_FRAME_RATE, format.frameRate)
                    }
                    if (format.rotationDegrees != 0) {
                        mediaFormat.setInteger(MediaFormat.KEY_ROTATION, format.rotationDegrees)
                    }
                    if (useStandardAdaptation) {
                        mediaFormat.setInteger(MediaFormat.KEY_MAX_WIDTH, codecMaxValues.width)
                        mediaFormat.setInteger(MediaFormat.KEY_MAX_HEIGHT, codecMaxValues.height)
                        if (codecMaxValues.inputSize > 0) {
                            mediaFormat.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, codecMaxValues.inputSize)
                        }
                    }
                    return mediaFormat
                }
                return super.getMediaFormat(
                    format,
                    codecMimeType,
                    codecMaxValues,
                    codecOperatingRate,
                    deviceNeedsNoPostProcessWorkaround,
                    tunnelingAudioSessionId,
                )
            }

            override fun getCodecMaxValues(
                codecInfo: MediaCodecInfo,
                format: Format,
                streamFormats: Array<Format>,
            ): CodecMaxValues {
                if (!useStandardAdaptation && shouldDisableSeamlessCodecAdaptation(codecInfo.name)) {
                    return super.getCodecMaxValues(codecInfo, format, arrayOf(format))
                }
                return super.getCodecMaxValues(codecInfo, format, streamFormats)
            }

            override fun canReuseCodec(
                codecInfo: MediaCodecInfo,
                oldFormat: Format,
                newFormat: Format,
            ): DecoderReuseEvaluation {
                if (
                    !useStandardAdaptation && !canReuseVideoDecoderOnFormatChange(
                        codecName = codecInfo.name,
                        oldWidth = oldFormat.width,
                        oldHeight = oldFormat.height,
                        oldCodecs = oldFormat.codecs,
                        newWidth = newFormat.width,
                        newHeight = newFormat.height,
                        newCodecs = newFormat.codecs,
                    )
                ) {
                    Log.i(
                        "AirPlayVideoPlayer",
                        "Disabling seamless reuse on ${codecInfo.name}: " +
                            "${oldFormat.width}x${oldFormat.height}(${oldFormat.codecs}) -> " +
                            "${newFormat.width}x${newFormat.height}(${newFormat.codecs})",
                    )
                    return DecoderReuseEvaluation(
                        codecInfo.name,
                        oldFormat,
                        newFormat,
                        DecoderReuseEvaluation.REUSE_RESULT_NO,
                        DecoderReuseEvaluation.DISCARD_REASON_VIDEO_MAX_RESOLUTION_EXCEEDED,
                    )
                }
                // Compare the same data MediaCodec was configured with. Otherwise
                // Media3 prefixes the next VP9 keyframe with 12 non-video bytes.
                val old = oldFormat.forVp9Decoder(codecInfo.name, codecInfo.secure)
                val next = newFormat.forVp9Decoder(codecInfo.name, codecInfo.secure)
                if (old !== oldFormat || next !== newFormat) {
                    val before = oldFormat.initializationData.singleOrNull()
                    val after = newFormat.initializationData.singleOrNull()
                    if (old === oldFormat || next === newFormat || !sameVp9Layout(before, after)
                    ) {
                        return DecoderReuseEvaluation(
                            codecInfo.name, oldFormat, newFormat, DecoderReuseEvaluation.REUSE_RESULT_NO,
                            DecoderReuseEvaluation.DISCARD_REASON_INITIALIZATION_DATA_CHANGED,
                        )
                    }
                }
                return super.canReuseCodec(codecInfo, old, next)
            }
        }
        out.add(hdrOutput?.wrap(videoRenderer) ?: videoRenderer)
    }
}

internal fun shouldAcceptVideoRemoteCommand(
    cmd: HlsRemoteCommand,
    activeSessionId: String?,
    activeMode: String?,
): Boolean = !activeSessionId.isNullOrBlank() &&
    cmd.sessionId == activeSessionId &&
    cmd.sourceMode == activeMode

internal fun inferInitialStreamMimeType(mediaUrl: String): String? {
    val trimmed = mediaUrl.trim()
    if (trimmed.isEmpty()) return null

    if (
        M3U8_EXT_REGEX.containsMatchIn(trimmed) ||
        M3U8_PATH_SEGMENT_REGEX.containsMatchIn(trimmed) ||
        M3U8_QUERY_PARAM_REGEX.containsMatchIn(trimmed)
    ) {
        return MimeTypes.APPLICATION_M3U8
    }

    val beforeQuery = trimmed.substringBefore('?').substringBefore('#')
    val schemeSep = beforeQuery.indexOf("://")
    val uriPath = if (schemeSep >= 0) {
        val pathStart = beforeQuery.indexOf('/', schemeSep + 3)
        if (pathStart >= 0) beforeQuery.substring(pathStart) else ""
    } else {
        beforeQuery
    }
    val lowerPath = uriPath.lowercase(Locale.US)
    if (lowerPath.contains("m3u8") && DIRECT_CONTAINER_EXTENSIONS.none { lowerPath.endsWith(it) }) {
        return MimeTypes.APPLICATION_M3U8
    }

    if (
        MPD_EXT_REGEX.containsMatchIn(trimmed) ||
        MPD_PATH_SEGMENT_REGEX.containsMatchIn(trimmed) ||
        MPD_QUERY_PARAM_REGEX.containsMatchIn(trimmed)
    ) {
        return MimeTypes.APPLICATION_MPD
    }

    return null
}

internal fun sanitizeMediaUrlForLog(mediaUrl: String): String {
    val trimmed = mediaUrl.trim()
    if (trimmed.isEmpty()) return ""
    val queryIdx = trimmed.indexOf('?')
    val fragmentIdx = trimmed.indexOf('#')
    val cutIdx = listOf(queryIdx, fragmentIdx).filter { it >= 0 }.minOrNull() ?: return trimmed
    return "${trimmed.substring(0, cutIdx)}?[redacted]"
}

internal sealed interface PlayerErrorOutcome {
    data class RetryWithMimeType(val mimeType: String?, val osdHint: String) : PlayerErrorOutcome
    data class RetryStrictAvc(val osdHint: String) : PlayerErrorOutcome
    data class AutoExit(val reason: String, val errorToast: String) : PlayerErrorOutcome
}

internal fun resolvePlayerErrorOutcome(
    retriedWithStrictAvc: Boolean,
    errorCodeName: String,
    currentMimeType: String? = null,
    triedMimeTypes: Set<String?> = setOf(currentMimeType),
): PlayerErrorOutcome {
    val cleanCode = errorCodeName.trim().ifBlank { "UNKNOWN" }
    if (cleanCode in CONTAINER_OR_MANIFEST_PARSING_ERROR_CODES) {
        val exhausted = triedMimeTypes + currentMimeType
        val candidates = listOf(MimeTypes.APPLICATION_M3U8, null, MimeTypes.APPLICATION_MPD)
        for (candidate in candidates) {
            if (candidate !in exhausted) {
                return when (candidate) {
                    MimeTypes.APPLICATION_M3U8 -> PlayerErrorOutcome.RetryWithMimeType(
                        mimeType = MimeTypes.APPLICATION_M3U8,
                        osdHint = "正在切换 HLS 流媒体模式重试…",
                    )
                    null -> PlayerErrorOutcome.RetryWithMimeType(
                        mimeType = null,
                        osdHint = "正在切换直连封装模式重试…",
                    )
                    else -> PlayerErrorOutcome.RetryWithMimeType(
                        mimeType = MimeTypes.APPLICATION_MPD,
                        osdHint = "正在切换 DASH 流媒体模式重试…",
                    )
                }
            }
        }
        return PlayerErrorOutcome.AutoExit(
            reason = "player_error:$cleanCode",
            errorToast = "视频无法播放（${cleanCode}，可能受加密限制或格式不支持），已自动返回待机",
        )
    }
    return if (!retriedWithStrictAvc) {
        PlayerErrorOutcome.RetryStrictAvc("正在切换 H.264 兼容模式重试…")
    } else {
        PlayerErrorOutcome.AutoExit(
            reason = "player_error:$cleanCode",
            errorToast = "视频无法播放（${cleanCode}，可能受加密限制或格式不支持），已自动返回待机",
        )
    }
}

@OptIn(UnstableApi::class)
@SuppressLint("WrongConstant") // defaultTsPayloadReaderFlags() returns 0 (valid empty @Flags bitmask)
private fun createMediaSourceForMimeType(
    mediaUrl: String,
    mimeType: String?,
    dataSourceFactory: DefaultDataSource.Factory,
    hdrOutput: HdrOutput,
    preview: StartupPreview?,
): MediaSource {
    val tsFlags = defaultTsPayloadReaderFlags()
    return when (mimeType) {
        MimeTypes.APPLICATION_M3U8 -> {
            val hlsExtractorFactory = DefaultHlsExtractorFactory(tsFlags, true)
            val mediaItem = MediaItem.Builder()
                .setUri(mediaUrl)
                .setMimeType(MimeTypes.APPLICATION_M3U8)
                .build()
            HlsMediaSource.Factory(previewSources(dataSourceFactory, preview))
                .apply {
                    if (android.net.Uri.parse(mediaUrl).host in relayHosts) {
                        setLoadErrorHandlingPolicy(AirPlayHlsPolicy())
                    }
                }
                .setExtractorFactory(hlsExtractorFactory)
                // With the RGB sink, inspect the first sample description before enable
                // even if a playlist omits VIDEO-RANGE. No separate network probe.
                .setAllowChunklessPreparation(!hdrOutput.inspectSamples)
                .setPlaylistParserFactory(hdrOutput)
                .createMediaSource(mediaItem)
        }
        MimeTypes.APPLICATION_MPD -> {
            val mediaItem = MediaItem.Builder()
                .setUri(mediaUrl)
                .setMimeType(MimeTypes.APPLICATION_MPD)
                .build()
            DefaultMediaSourceFactory(dataSourceFactory).createMediaSource(mediaItem)
        }
        else -> {
            val extractorsFactory = DefaultExtractorsFactory().setTsExtractorFlags(tsFlags)
            val mediaItemBuilder = MediaItem.Builder().setUri(mediaUrl)
            if (mimeType != null) {
                mediaItemBuilder.setMimeType(mimeType)
            }
            DefaultMediaSourceFactory(dataSourceFactory, extractorsFactory)
                .createMediaSource(mediaItemBuilder.build())
        }
    }
}

/**
 * AirPlay HLS/MP4 Direct Video Player backed by AndroidX Media3 ExoPlayer with TV D-pad controls
 * and bidirectional AirPlay playback reporting + remote scrub/rate/stop handling.
 */
@OptIn(UnstableApi::class)
@Composable
fun AirPlayVideoPlayerScreen(
    loadingScalePct: Int,
    mediaUrl: String,
    displayWidth: Int,
    displayHeight: Int,
    activeSessionId: String = "",
    activeMode: String = "",
    startPositionMs: Long = 0L,
    remoteCommands: Flow<HlsRemoteCommand> = emptyFlow(),
    consumeInitialTransport: (String) -> PendingHlsTransportState? = { null },
    onFirstFrameRendered: () -> Unit = {},
    onPlaybackStateReport: (VideoPlaybackStateReport) -> Unit = {},
    onDiagnosticsReport: (ExoVideoDiagnostics) -> Unit = {},
    onExit: (reason: String, errorToast: String?) -> Unit,
) {
    val context = LocalContext.current
    var osdVisible by remember { mutableStateOf(true) }
    var osdHint by remember { mutableStateOf("OK 暂停 · 左右 ±10s · ↑ 清晰度 / 倍速 · ↓ 字幕 · 返回退出") }
    var isPlaying by remember(mediaUrl) { mutableStateOf(false) }
    var playWhenReadyState by remember(mediaUrl) { mutableStateOf(true) }
    var playbackState by remember(mediaUrl) { mutableIntStateOf(Player.STATE_BUFFERING) }
    var positionMs by remember(mediaUrl) { mutableLongStateOf(startPositionMs) }
    var lastNonZeroVolume by remember(mediaUrl) { mutableFloatStateOf(1.0f) }
    var playbackErrorText by remember(mediaUrl) { mutableStateOf<String?>(null) }
    var retriedWithStrictAvc by remember(mediaUrl) { mutableStateOf(false) }
    val initialMime = remember(mediaUrl) { inferInitialStreamMimeType(mediaUrl) }
    val preview = remember(activeSessionId, mediaUrl, activeMode) {
        StartupPreview()
    }
    var currentMimeType by remember(mediaUrl) { mutableStateOf(initialMime) }
    var triedMimeTypes by remember(mediaUrl) { mutableStateOf<Set<String?>>(setOf(initialMime)) }
    var preferSoftwareVideoDecoder by remember(mediaUrl) { mutableStateOf(false) }
    var surfaceFallback by remember(mediaUrl) { mutableStateOf(false) }
    var failedVideoMimes by remember(mediaUrl) { mutableStateOf(emptySet<String>()) }
    var failedVariants by remember(mediaUrl) { mutableStateOf(emptySet<String>()) }
    var resumeVolume by remember(mediaUrl) { mutableFloatStateOf(1f) }
    var audioRetried by remember(mediaUrl) { mutableStateOf(false) }
    var networkRetried by remember(mediaUrl) { mutableStateOf(false) }
    val metrics = context.resources.displayMetrics
    val rgbOutput = useUhdVideoSurface(
        Build.MODEL, Build.VERSION.SDK_INT, displayWidth, displayHeight, metrics.widthPixels,
        metrics.heightPixels, surfaceFallback, preferSoftwareVideoDecoder,
    )
    var hasRenderedFirstFrame by remember(mediaUrl, rgbOutput, surfaceFallback, preferSoftwareVideoDecoder, failedVideoMimes, failedVariants) { mutableStateOf(false) }
    var resumePositionOnRebuildMs by remember(mediaUrl) { mutableLongStateOf(startPositionMs) }

    val dataSourceFactory = remember(context) {
        val httpDataSourceFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(10_000)
            .setReadTimeoutMs(15_000)
        DefaultDataSource.Factory(context, httpDataSourceFactory)
    }

    val bandwidthMeter = remember(context, mediaUrl, preferSoftwareVideoDecoder) {
        DefaultBandwidthMeter.Builder(context)
            .setInitialBitrateEstimate(10_000_000L)
            .build()
    }

    val limits = videoLimits(displayWidth, displayHeight, retriedWithStrictAvc, preferSoftwareVideoDecoder)
    val rebuilding = preferSoftwareVideoDecoder || surfaceFallback || failedVideoMimes.isNotEmpty() || failedVariants.isNotEmpty()
    val playbackStartedMs = remember(mediaUrl, startPositionMs) { SystemClock.elapsedRealtime() }
    val decoderState = remember(mediaUrl, startPositionMs, surfaceFallback, preferSoftwareVideoDecoder, failedVideoMimes, failedVariants) {
        DirectDecoderState(playbackStartedMs)
    }
    val transport = remember(decoderState, rgbOutput) { PlaybackTransport() }
    val nativeOutput = remember(decoderState, rgbOutput) { mutableStateOf(false) }
    val hdrOutput = remember(nativeOutput) {
        HdrOutput(onNative = if (rgbOutput) ({ nativeOutput.value = true }) else null, failedVariants = failedVariants)
    }
    val selector = remember(hdrOutput) { DirectVideoTrackSelector(context, hdrOutput) }
    var lastSpeed by remember(mediaUrl) { mutableFloatStateOf(1f) }
    val player = remember(mediaUrl, startPositionMs, preferSoftwareVideoDecoder, rgbOutput, surfaceFallback, failedVideoMimes, failedVariants) {
        val pendingTransport = if (!rebuilding) {
            consumeInitialTransport(activeSessionId)
        } else {
            null
        }
        val initialSeekMs = if (rebuilding) {
            resumePositionOnRebuildMs.coerceAtLeast(0L)
        } else {
            (pendingTransport?.scrubPositionMs ?: startPositionMs).coerceAtLeast(0L)
        }
        val initialPlayWhenReady = if (rebuilding) {
            playWhenReadyState
        } else {
            pendingTransport?.desiredRate?.let { it > 0.01f } ?: true
        }
        val effectiveMime = if (rebuilding) currentMimeType else initialMime
        Log.i(
            "AirPlayVideoPlayer",
            "Preparing stream mode=$activeMode " +
                "mime=${effectiveMime ?: "progressive"} swDecoder=$preferSoftwareVideoDecoder " +
                "seekMs=$initialSeekMs playWhenReady=$initialPlayWhenReady pending=${pendingTransport != null}",
        )
        val mediaSourceFactory = DefaultMediaSourceFactory(dataSourceFactory)
        val renderersFactory = createAirPlayRenderersFactory(
            context, preferSoftwareVideoDecoder, surfaceFallback, decoderState, failedVideoMimes, hdrOutput.takeIf { rgbOutput },
        )
        selector.apply {
            setParameters(
                buildUponParameters()
                    .setExceedVideoConstraintsIfNecessary(false)
                    .setExceedRendererCapabilitiesIfNecessary(false)
                    .setAllowVideoMixedMimeTypeAdaptiveness(false)
                    .setViewportSize(limits.width, limits.height, true)
                    .setMaxVideoSize(limits.width, limits.height),
            )
        }
        ExoPlayer.Builder(context, renderersFactory)
            .setTrackSelector(selector)
            .setMediaSourceFactory(mediaSourceFactory)
            .setBandwidthMeter(bandwidthMeter)
            .apply {
                // Lower only the initial gate. Keep Media3's reservoir and full
                // rebuffer threshold for sustained 4K and variable networks.
                if (effectiveMime == MimeTypes.APPLICATION_M3U8 && activeMode != "dlna_video") {
                    setLoadControl(DefaultLoadControl.Builder().setBufferDurationsMs(
                        DefaultLoadControl.DEFAULT_MIN_BUFFER_MS, DefaultLoadControl.DEFAULT_MAX_BUFFER_MS,
                        1_000, DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS,
                    ).build())
                }
            }
            .build()
            .apply {
                volume = resumeVolume
                val trackParamsBuilder = trackSelectionParameters.buildUpon()
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                if (retriedWithStrictAvc || preferSoftwareVideoDecoder) {
                    trackParamsBuilder
                        .setPreferredVideoMimeTypes(MimeTypes.VIDEO_H264)
                }
                if (preferSoftwareVideoDecoder) trackParamsBuilder.setMaxVideoFrameRate(30)
                trackSelectionParameters = trackParamsBuilder.build()
                addAnalyticsListener(transport)
                addAnalyticsListener(decoderState.startup)
                if (com.quickscreen.tv.BuildConfig.DEBUG) {
                    addAnalyticsListener(object : AnalyticsListener {
                        override fun onVideoInputFormatChanged(
                            eventTime: AnalyticsListener.EventTime, format: Format,
                            decoderReuseEvaluation: DecoderReuseEvaluation?,
                        ) {
                            val reuse = decoderReuseEvaluation
                            Log.i(
                                "AirPlayVideoPlayer",
                                "ABR input=${format.width}x${format.height} mime=${format.sampleMimeType} " +
                                    "positionMs=${eventTime.currentPlaybackPositionMs} bufferMs=${eventTime.totalBufferedDurationMs} " +
                                    "reuse=${reuse?.result} discard=${reuse?.discardReasons}",
                            )
                        }
                    })
                }
                // Counts frames submitted for presentation, after effects and frame dropping.
                setVideoFrameMetadataListener { _, _, _, _ -> decoderState.outputFrames.incrementAndGet() }
                setMediaSource(createMediaSourceForMimeType(mediaUrl, effectiveMime, dataSourceFactory, hdrOutput, preview))
                if (initialSeekMs > 0L) seekTo(initialSeekMs)
                val initialRate = if (rebuilding) lastSpeed else pendingTransport?.desiredRate
                if (initialRate != null && initialRate > 0.01f) {
                    setPlaybackSpeed(initialRate.coerceIn(0.25f, 3.0f))
                }
                positionMs = initialSeekMs
                playWhenReadyState = initialPlayWhenReady
                playWhenReady = initialPlayWhenReady
                if (failedVideoMimes.isEmpty()) prepare()
            }
    }

    // Give media.codec a chance to recover. A change of player cancels stale retries.
    var retryPending by remember(player) { mutableStateOf(failedVideoMimes.isNotEmpty()) }
    LaunchedEffect(player, retryPending) {
        if (!retryPending) return@LaunchedEffect
        delay(1_000)
        retryPending = false
        player.prepare()
    }

    // Compose may suspend disposal while the activity is stopped. Silence
    // the old stream immediately even when no further UI frame is scheduled.
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, player) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) player.stop()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val playback = remember(player) { PlaybackMenu().apply { speed = player.playbackParameters.speed } }
    var displayedHeight by remember(player) { mutableIntStateOf(player.videoSize.height) }
    var variants by remember(player) { mutableStateOf(emptyList<VideoVariant>()) }
    val choice = remember(variants, limits, failedVideoMimes) { limits.afterFailure(variants, failedVideoMimes) }
    LaunchedEffect(choice, limits) {
        if (com.quickscreen.tv.BuildConfig.DEBUG && choice.summary.isNotEmpty()) {
            Log.d("AirPlayVideoPlayer", "Video variants ${choice.summary}, limit=${limits.width}x${limits.height} pick=${choice.preferred} reason=${choice.reason}")
        }
    }

    fun emitPlaybackReport(targetPlayer: ExoPlayer = player) {
        val pos = targetPlayer.currentPosition.coerceAtLeast(0L)
        val dur = targetPlayer.duration.takeIf { it > 0L } ?: 0L
        onPlaybackStateReport(
            buildVideoPlaybackStateReport(
                playWhenReady = targetPlayer.playWhenReady,
                isPlaying = targetPlayer.isPlaying,
                playbackState = targetPlayer.playbackState,
                currentPositionMs = pos,
                durationMs = dur,
                speed = targetPlayer.playbackParameters.speed,
            ),
        )
    }

    LaunchedEffect(player, remoteCommands, activeSessionId, activeMode) {
        remoteCommands.collect { cmd ->
            if (!shouldAcceptVideoRemoteCommand(cmd, activeSessionId, activeMode)) {
                return@collect
            }
            Log.i("AirPlayVideoPlayer", "Remote command accepted: $cmd")
            when (cmd) {
                is HlsRemoteCommand.Scrub -> {
                    player.seekTo(cmd.positionMs)
                    positionMs = cmd.positionMs
                    osdHint = "已定位至 ${formatDuration(cmd.positionMs)}"
                    osdVisible = true
                    emitPlaybackReport(player)
                }
                is HlsRemoteCommand.SetRate -> {
                    if (cmd.rate <= 0.01f) {
                        player.pause()
                        playWhenReadyState = false
                        osdHint = "已暂停"
                    } else {
                        val speed = resumedSpeed(cmd.rate, player.playWhenReady, player.playbackParameters.speed)
                        if (player.playbackState == Player.STATE_IDLE) {
                            player.prepare()
                        }
                        player.setPlaybackSpeed(speed)
                        player.play()
                        playWhenReadyState = true
                        osdHint = if (abs(speed - 1.0f) > 0.01f) {
                            "倍速 ${speedLabel(speed)}"
                        } else {
                            "继续播放"
                        }
                    }
                    osdVisible = true
                    emitPlaybackReport(player)
                }
                is HlsRemoteCommand.SetVolume -> {
                    val clamped = cmd.volumePercent.coerceIn(0, 100)
                    val gain = clamped / 100f
                    if (gain > 0f) lastNonZeroVolume = gain
                    player.volume = gain
                    osdHint = "音量 $clamped%"
                    osdVisible = true
                }
                is HlsRemoteCommand.SetMuted -> {
                    if (cmd.muted) {
                        if (player.volume > 0f) lastNonZeroVolume = player.volume
                        player.volume = 0f
                        osdHint = "已静音"
                    } else {
                        player.volume = lastNonZeroVolume.coerceIn(0.05f, 1.0f)
                        osdHint = "取消静音"
                    }
                    osdVisible = true
                }
                is HlsRemoteCommand.Stop -> {
                    onExit("player_exit", null)
                }
            }
        }
    }

    fun retryStandardSurface(): Boolean {
        if (surfaceFallback || ((!rgbOutput || nativeOutput.value) && !decoderState.adaptiveMtkAttempted)) return false
        resumePositionOnRebuildMs = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
        playWhenReadyState = player.playWhenReady
        surfaceFallback = true
        Log.w("AirPlayVideoPlayer", "Retrying with the standard hardware surface")
        return true
    }

    val subtitles = remember(player) { SubtitleMenu(context) }
    subtitles.Bind(player, retriedWithStrictAvc)
    DisposableEffect(player) {
        fun updateMenus(tracks: Tracks) {
            subtitles.update(tracks)
            val options = selector.options.filter { option -> tracks.groups.any { it.mediaTrackGroup == option.group } }
            variants = options.map { it.track }
            val current = tracks.groups.firstOrNull { it.type == C.TRACK_TYPE_VIDEO && it.isSelected }
            val mime = current?.let { group ->
                (0 until group.length).firstOrNull(group::isTrackSelected)?.let { group.getTrackFormat(it).sampleMimeType }
            }
            playback.update(if (preferSoftwareVideoDecoder) emptyList() else options,
                limits, retriedWithStrictAvc, mime)
        }
        val listener = object : Player.Listener {
            override fun onMediaMetadataChanged(mediaMetadata: MediaMetadata) {
                preview.offer(mediaMetadata.artworkData)
            }

            override fun onPlaybackParametersChanged(parameters: androidx.media3.common.PlaybackParameters) {
                playback.speed = parameters.speed
                lastSpeed = parameters.speed
                emitPlaybackReport(player)
            }

            override fun onTracksChanged(tracks: Tracks) {
                updateMenus(tracks)
                if (!preferSoftwareVideoDecoder) return
                for (group in tracks.groups) {
                    if (group.type != C.TRACK_TYPE_VIDEO) continue
                    val mediaTrackGroup = group.mediaTrackGroup
                    val dims = (0 until mediaTrackGroup.length).map { idx ->
                        val f = mediaTrackGroup.getFormat(idx)
                        f.width to f.height
                    }
                    val safeIndices = selectSoftwareSafeVideoTrackIndices(dims).filter { idx ->
                        val f = mediaTrackGroup.getFormat(idx)
                        f.width <= limits.width && f.height <= limits.height &&
                            f.frameRate <= 30f && group.isTrackSupported(idx)
                    }
                    if (
                        safeIndices.isNotEmpty() &&
                        safeIndices.size < mediaTrackGroup.length &&
                        player.trackSelectionParameters.overrides[mediaTrackGroup]?.trackIndices != safeIndices
                    ) {
                        Log.i(
                            "AirPlayVideoPlayer",
                            "Software decoder restricting video tracks to mod-16 safe indices=$safeIndices from dims=$dims",
                        )
                        player.trackSelectionParameters = player.trackSelectionParameters
                            .buildUpon()
                            .setOverrideForType(TrackSelectionOverride(mediaTrackGroup, safeIndices))
                            .build()
                        break
                    }
                }
            }

            override fun onRenderedFirstFrame() {
                if (preview.waiting) {
                    val hadArtwork = preview.artwork != null
                    preview.rendered()
                    Log.i("AirPlayVideoPlayer", "Startup firstFrameMs=${SystemClock.elapsedRealtime() - playbackStartedMs} " +
                        "embeddedArtwork=$hadArtwork")
                }
                Log.i(
                    "AirPlayVideoPlayer",
                    "onRenderedFirstFrame swDecoder=$preferSoftwareVideoDecoder posMs=${player.currentPosition}",
                )
                hasRenderedFirstFrame = true
                playbackErrorText = null
                onFirstFrameRendered()
                emitPlaybackReport(player)
            }

            override fun onVideoSizeChanged(videoSize: VideoSize) {
                val requested = playback.fixed?.track
                if (requested != null && osdVisible && requested.height == videoSize.height &&
                    osdHint == manualQualityStatus(requested.height, displayedHeight) + " · " + requested.label
                ) {
                    osdHint = manualQualityStatus(requested.height, videoSize.height) + " · " + requested.label
                }
                displayedHeight = videoSize.height
                Log.i(
                    "AirPlayVideoPlayer",
                    "onVideoSizeChanged ${videoSize.width}x${videoSize.height} swDecoder=$preferSoftwareVideoDecoder",
                )
            }

            override fun onIsPlayingChanged(playing: Boolean) {
                Log.i(
                    "AirPlayVideoPlayer",
                    "onIsPlayingChanged playing=$playing state=${player.playbackState} pwr=${player.playWhenReady}",
                )
                isPlaying = playing
                emitPlaybackReport(player)
            }

            override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                Log.i(
                    "AirPlayVideoPlayer",
                    "onPlayWhenReadyChanged playWhenReady=$playWhenReady reason=$reason state=${player.playbackState}",
                )
                playWhenReadyState = playWhenReady
                emitPlaybackReport(player)
            }

            override fun onPositionDiscontinuity(
                oldPosition: Player.PositionInfo,
                newPosition: Player.PositionInfo,
                reason: Int,
            ) {
                positionMs = newPosition.positionMs.coerceAtLeast(0L)
                emitPlaybackReport(player)
            }

            override fun onPlaybackStateChanged(state: Int) {
                Log.i(
                    "AirPlayVideoPlayer",
                    "onPlaybackStateChanged state=$state pwr=${player.playWhenReady} playing=${player.isPlaying}",
                )
                playbackState = state
                if (state == Player.STATE_READY) {
                    playbackErrorText = null
                    emitPlaybackReport(player)
                } else if (state == Player.STATE_ENDED) {
                    val endDurationMs = player.duration.coerceAtLeast(0L)
                    onPlaybackStateReport(
                        buildVideoPlaybackStateReport(
                            playWhenReady = false,
                            isPlaying = false,
                            playbackState = Player.STATE_ENDED,
                            currentPositionMs = endDurationMs,
                            durationMs = endDurationMs,
                        ),
                    )
                    onExit("player_exit", null)
                } else {
                    emitPlaybackReport(player)
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                Log.w(
                    "AirPlayVideoPlayer",
                    "Playback error (${error.errorCodeName}) mime=${currentMimeType ?: "progressive"}",
                )
                resumeVolume = player.volume
                if (currentMimeType == MimeTypes.APPLICATION_M3U8 && activeMode != "dlna_video" &&
                    error.errorCode == PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS
                ) {
                    val request = generateSequence<Throwable>(error) { it.cause }.take(8)
                        .filterIsInstance<HttpDataSource.InvalidResponseCodeException>().firstOrNull()
                    val ladder = (player.currentManifest as? HlsManifest)?.multivariantPlaylist?.variants.orEmpty()
                    val failed = request?.let { http -> ladder.firstOrNull { it.url == http.dataSpec.uri }?.format?.id }
                    val next = failed?.let { excludeFailedVariant(ladder.mapNotNull { it.format.id }, it, failedVariants) }
                    if (next != null) {
                        resumePositionOnRebuildMs = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                        playWhenReadyState = player.playWhenReady
                        failedVariants = next
                        osdHint = "当前分轨不可用，正在切换清晰度…"
                        osdVisible = true
                        return
                    }
                }
                val mime = (error as? ExoPlaybackException)?.rendererFormat?.sampleMimeType
                val decoderError = error.errorCode == PlaybackException.ERROR_CODE_DECODER_INIT_FAILED ||
                    error.errorCode == PlaybackException.ERROR_CODE_DECODING_FAILED
                val networkError = error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT ||
                    error.errorCode == PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS
                if ((isVideoQueueFailure(error) || error.errorCode == PlaybackException.ERROR_CODE_VIDEO_FRAME_PROCESSING_FAILED ||
                        (decoderError && mime?.startsWith("video/") == true && mime != MimeTypes.VIDEO_VP9)) &&
                    retryStandardSurface()
                ) return
                val excluded = if (mime != null) failedVideoMimes + mime else failedVideoMimes
                val alternative = limits.afterFailure(variants, excluded).preferred
                val recovery = recoveryFor(
                    mime, decoderError, networkError,
                    retryUsed = if (networkError) networkRetried else audioRetried,
                    failed = failedVideoMimes, alternativeAvailable = alternative != null,
                )
                when (recovery) {
                    PlaybackRecovery.SWITCH_VIDEO -> {
                        resumePositionOnRebuildMs = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                        playWhenReadyState = player.playWhenReady
                        Log.w("AirPlayVideoPlayer", "Decoder fallback failedMime=$mime nextMime=$alternative")
                        failedVideoMimes = excluded
                        osdHint = "${failedDecoderSummary(excluded)}，正在切换可用视频轨道…"
                        osdVisible = true
                        return
                    }
                    PlaybackRecovery.RETRY_AUDIO, PlaybackRecovery.RETRY_NETWORK -> {
                        if (networkError) networkRetried = true else audioRetried = true
                        retryPending = true
                        osdHint = if (networkError) "网络请求失败，正在重试…" else "音频解码失败，正在重试…"
                        osdVisible = true
                        return
                    }
                    PlaybackRecovery.STOP -> {
                        onPlaybackStateReport(
                            buildVideoPlaybackStateReport(false, false, Player.STATE_IDLE, positionMs, 0L),
                        )
                        onExit("player_error:${error.errorCodeName}", "播放失败（${error.errorCodeName}），已停止重试")
                        return
                    }
                    PlaybackRecovery.DEFAULT -> Unit
                }
                when (
                    val outcome = resolvePlayerErrorOutcome(
                        retriedWithStrictAvc = retriedWithStrictAvc,
                        errorCodeName = error.errorCodeName,
                        currentMimeType = currentMimeType,
                        triedMimeTypes = triedMimeTypes,
                    )
                ) {
                    is PlayerErrorOutcome.RetryWithMimeType -> {
                        transport.reset()
                        currentMimeType = outcome.mimeType
                        triedMimeTypes = triedMimeTypes + outcome.mimeType
                        Log.i(
                            "AirPlayVideoPlayer",
                            "Retrying stream nextMime=${outcome.mimeType ?: "progressive"} after=${error.errorCodeName}",
                        )
                        val resumePos = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                        player.setMediaSource(
                            createMediaSourceForMimeType(mediaUrl, outcome.mimeType, dataSourceFactory, hdrOutput, preview),
                        )
                        if (resumePos > 0L) player.seekTo(resumePos)
                        player.prepare()
                        player.play()
                        osdHint = outcome.osdHint
                        osdVisible = true
                    }
                    is PlayerErrorOutcome.RetryStrictAvc -> {
                        retriedWithStrictAvc = true
                        playback.update(emptyList(), limits, true, null)
                        player.trackSelectionParameters = player.trackSelectionParameters
                            .buildUpon()
                            .clearOverridesOfType(C.TRACK_TYPE_VIDEO)
                            .setPreferredVideoMimeTypes(MimeTypes.VIDEO_H264)
                            .setMaxVideoSize(minOf(limits.width, 1920), minOf(limits.height, 1080))
                            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                            .build()
                        val resumePos = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                        if (resumePos > 0L) player.seekTo(resumePos)
                        player.prepare()
                        player.play()
                        osdHint = outcome.osdHint
                        osdVisible = true
                    }
                    is PlayerErrorOutcome.AutoExit -> {
                        playbackErrorText = outcome.errorToast
                        onPlaybackStateReport(
                            buildVideoPlaybackStateReport(
                                playWhenReady = false,
                                isPlaying = false,
                                playbackState = Player.STATE_IDLE,
                                currentPositionMs = positionMs,
                                durationMs = 0L,
                            ),
                        )
                        onExit(outcome.reason, outcome.errorToast)
                    }
                }
            }
        }
        player.addListener(listener)
        preview.offer(player.mediaMetadata.artworkData)
        updateMenus(player.currentTracks)
        lastSpeed = player.playbackParameters.speed
        emitPlaybackReport(player)
        onDispose {
            player.removeListener(listener)
            player.stop()
            player.clearVideoSurface()
            player.release()
        }
    }

    LaunchedEffect(osdVisible, osdHint) {
        if (osdVisible) {
            delay(3_000)
            osdVisible = false
        }
    }

    val fixedVideo = playback.fixed?.track
    val availableVideo by androidx.compose.runtime.rememberUpdatedState(
        choice.summary + when {
            fixedVideo != null -> "（${manualQualityStatus(fixedVideo.height, displayedHeight)}）"
            failedVideoMimes.isNotEmpty() -> "（${failedDecoderSummary(failedVideoMimes)}）"
            preferSoftwareVideoDecoder -> "（软解回退）"
            retriedWithStrictAvc -> "（兼容回退）"
            surfaceFallback -> "（显示兼容模式）"
            choice.best != null -> "（自动 · ${choice.reason}）"
            else -> ""
        },
    )
    LaunchedEffect(player, bandwidthMeter) {
        var tick = 0
        val frameWindow = VideoFrameWindow(android.os.SystemClock.elapsedRealtime(), decoderState.outputFrames.get())
        while (true) {
            delay(500L)
            positionMs = player.currentPosition.coerceAtLeast(0L)
            emitPlaybackReport(player)
            tick += 1
            if (tick % 2 == 0) {
                val fmt = player.videoFormat
                val counters = player.videoDecoderCounters?.apply { ensureUpdated() }
                val avgProcMs = if (counters != null && counters.videoFrameProcessingOffsetCount > 0) {
                    (counters.totalVideoFrameProcessingOffsetUs.toDouble() / counters.videoFrameProcessingOffsetCount.toDouble()) / 1_000.0
                } else {
                    null
                }
                val codecLabel = when {
                    fmt?.sampleMimeType?.contains("hevc", ignoreCase = true) == true ||
                        fmt?.codecs?.startsWith("hvc", ignoreCase = true) == true ||
                        fmt?.codecs?.startsWith("hev", ignoreCase = true) == true -> "H.265"
                    fmt?.sampleMimeType?.contains("avc", ignoreCase = true) == true ||
                        fmt?.codecs?.startsWith("avc", ignoreCase = true) == true -> "H.264"
                    fmt?.sampleMimeType?.contains("vp9", ignoreCase = true) == true -> "VP9"
                    fmt?.sampleMimeType?.contains("av01", ignoreCase = true) == true -> "AV1"
                    else -> fmt?.sampleMimeType?.substringAfter("/")?.uppercase(Locale.US)
                }
                val decoder = decoderState.active
                val sample = frameWindow.sample(android.os.SystemClock.elapsedRealtime(),
                    decoderState.outputFrames.get(), counters?.droppedBufferCount ?: 0, counters)
                onDiagnosticsReport(
                    ExoVideoDiagnostics(
                        decoderName = decoder?.name,
                        isHardware = decoder?.hardwareAccelerated ?: !preferSoftwareVideoDecoder,
                        availableVideo = availableVideo,
                        mediaProtocol = transport.label(currentMimeType),
                        startup = if (currentMimeType == MimeTypes.APPLICATION_M3U8 && activeMode != "dlna_video") {
                            decoderState.startup.summary()
                        } else null,
                        videoCodec = codecLabel,
                        width = fmt?.width?.takeIf { it > 0 } ?: player.videoSize.width,
                        height = fmt?.height?.takeIf { it > 0 } ?: player.videoSize.height,
                        trackBitrateBps = fmt?.bitrate?.takeIf { it > 0 } ?: 0,
                        estimatedBandwidthBps = bandwidthMeter.bitrateEstimate.coerceAtLeast(0L),
                        outputFps = sample.fps,
                        speed = player.playbackParameters.speed,
                        recentDrops = sample.drops,
                        droppedFrames = counters?.droppedBufferCount ?: 0,
                        avgProcessingOffsetMs = avgProcMs,
                        bufferedMs = player.totalBufferedDuration.coerceAtLeast(0L),
                        isPlaying = player.isPlaying,
                    ),
                )
            }
        }
    }

    LaunchedEffect(player, hasRenderedFirstFrame, preferSoftwareVideoDecoder) {
        if (hasRenderedFirstFrame || preferSoftwareVideoDecoder) return@LaunchedEffect
        var activePlayWhenReadyMs = 0L
        while (!hasRenderedFirstFrame && !preferSoftwareVideoDecoder) {
            delay(500L)
            if (player.playWhenReady && (currentMimeType != MimeTypes.APPLICATION_M3U8 || decoderState.startup.hasInput)) {
                activePlayWhenReadyMs += 500L
            }
            if (activePlayWhenReadyMs >= 8_000L && !hasRenderedFirstFrame && player.videoFormat != null) {
                if (retryStandardSurface()) break
                Log.w(
                    "AirPlayVideoPlayer",
                    "Hardware video decoder stalled without rendering first frame after ${activePlayWhenReadyMs}ms " +
                        "(format=${player.videoFormat?.sampleMimeType} ${player.videoFormat?.width}x${player.videoFormat?.height}); " +
                        "rebuilding with software video decoder",
                )
                resumePositionOnRebuildMs = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                osdHint = "正在切换兼容视频解码器重试…"
                osdVisible = true
                preferSoftwareVideoDecoder = true
                break
            }
        }
    }

    LaunchedEffect(player, hasRenderedFirstFrame, preferSoftwareVideoDecoder) {
        if (!hasRenderedFirstFrame || preferSoftwareVideoDecoder) return@LaunchedEffect
        var anchorPosMs = player.currentPosition.coerceAtLeast(0L)
        var anchorRenderedFrames = player.videoDecoderCounters
            ?.apply { ensureUpdated() }
            ?.renderedOutputBufferCount ?: 0
        while (hasRenderedFirstFrame && !preferSoftwareVideoDecoder) {
            delay(500L)
            val currentPos = player.currentPosition.coerceAtLeast(0L)
            val renderedFrames = player.videoDecoderCounters
                ?.apply { ensureUpdated() }
                ?.renderedOutputBufferCount ?: 0
            if (!player.isPlaying || renderedFrames > anchorRenderedFrames || currentPos < anchorPosMs) {
                anchorPosMs = currentPos
                anchorRenderedFrames = renderedFrames
                continue
            }
            if (
                player.isPlaying &&
                hasPostFirstFrameVideoFreeze(
                    positionAdvanceMs = currentPos - anchorPosMs,
                    renderedFrameDelta = renderedFrames - anchorRenderedFrames,
                )
            ) {
                if (retryStandardSurface()) break
                Log.w(
                    "AirPlayVideoPlayer",
                    "Post-first-frame video freeze detected (renderedFrames=$renderedFrames currentPos=${currentPos}ms " +
                        "anchorPos=${anchorPosMs}ms); rebuilding with software video decoder",
                )
                resumePositionOnRebuildMs = currentPos
                osdHint = "检测到视频帧停滞，正在切换兼容解码器恢复…"
                osdVisible = true
                preferSoftwareVideoDecoder = true
                break
            }
        }
    }

    val videoFocus = remember { FocusRequester() }
    LaunchedEffect(Unit) { videoFocus.requestFocus() }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .focusRequester(videoFocus)
            .onPreviewKeyEvent { keyEvent ->
                if (keyEvent.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                val event = keyEvent.nativeKeyEvent
                if (!subtitles.visible) {
                    val hint = playback.handle(event.keyCode, event.repeatCount, player)
                    if (hint != null) {
                        osdVisible = hint.isNotBlank()
                        if (osdVisible) {
                            osdHint = hint
                            if (com.quickscreen.tv.BuildConfig.DEBUG) Log.d("AirPlayVideoPlayer", "Playback menu: $hint")
                            emitPlaybackReport(player)
                        }
                        return@onPreviewKeyEvent true
                    }
                }
                if (!playback.visible && subtitles.handle(event.keyCode, event.repeatCount)) {
                    osdVisible = false
                    return@onPreviewKeyEvent true
                }
                when (keyEvent.nativeKeyEvent.keyCode) {
                    KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                        if (player.playWhenReady) {
                            player.pause()
                            playWhenReadyState = false
                            osdHint = "已暂停"
                        } else {
                            if (player.playbackState == Player.STATE_IDLE) {
                                player.prepare()
                            }
                            player.play()
                            playWhenReadyState = true
                            osdHint = "继续播放"
                        }
                        osdVisible = true
                        emitPlaybackReport(player)
                        true
                    }
                    KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_MEDIA_REWIND -> {
                        val target = (player.currentPosition - 10_000L).coerceAtLeast(0L)
                        player.seekTo(target)
                        positionMs = target
                        osdHint = "快退 10 秒"
                        osdVisible = true
                        emitPlaybackReport(player)
                        true
                    }
                    KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> {
                        val dur = player.duration.takeIf { it > 0L } ?: Long.MAX_VALUE
                        val target = (player.currentPosition + 10_000L).coerceAtMost(dur)
                        player.seekTo(target)
                        positionMs = target
                        osdHint = "快进 10 秒"
                        osdVisible = true
                        emitPlaybackReport(player)
                        true
                    }
                    KeyEvent.KEYCODE_BACK -> {
                        onExit("player_exit", null)
                        true
                    }
                    else -> false
                }
            }
            .focusable(),
    ) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                PlayerView(ctx).apply {
                    useController = false
                    // This view is scoped to one media generation. Leave its last frame
                    // on screen if a decoder reset is unavoidable within that item.
                    setKeepContentOnPlayerReset(true)
                }
            },
            update = { view ->
                view.subtitleView?.let(subtitles::style)
                val useRgb = rgbOutput && !nativeOutput.value
                val fill = AspectRatioFrameLayout.RESIZE_MODE_FILL
                if (view.player !== player || (view.resizeMode == fill) != useRgb) {
                    val holder = (view.videoSurfaceView as? SurfaceView)?.holder
                    // GL already letterboxes the source to fit the output surface.
                    if (useRgb) {
                        view.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FILL
                        holder?.setFixedSize(displayWidth, displayHeight)
                    } else {
                        view.resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
                        holder?.setSizeFromLayout()
                    }
                    view.player = player
                }
            },
            onRelease = { view -> view.player = null },
        )

        val errorMessage = playbackErrorText
        val showPreview = preview.waiting && errorMessage == null
        if (showPreview) {
            VideoLoadingScreen(preview.artwork, paused = !playWhenReadyState, scalePct = loadingScalePct)
        }
        if (errorMessage != null) {
            Box(
                modifier = Modifier
                    .align(Alignment.Center)
                    .padding(horizontal = 48.dp)
                    .background(Color(0xE60F172A), RoundedCornerShape(16.dp))
                    .padding(horizontal = 28.dp, vertical = 20.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = errorMessage,
                    color = Color(0xFFFCA5A5),
                    fontSize = 20.sp,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                )
            }
        }

        val isBufferingActive = playWhenReadyState && playbackState == Player.STATE_BUFFERING
        if (!showPreview && !playback.visible && !subtitles.visible && (osdVisible || isBufferingActive)) {
            val effectiveHint = if (isBufferingActive) "缓冲中…" else osdHint
            Row(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 36.dp)
                    .background(Color(0xCC0F172A), RoundedCornerShape(999.dp))
                    .padding(horizontal = 24.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = when {
                        isBufferingActive -> "⏳"
                        isPlaying -> "▶"
                        else -> "⏸"
                    },
                    color = Color.White,
                    fontSize = 18.sp,
                )
                Text(
                    text = "$effectiveHint  (${formatDuration(positionMs)})",
                    color = Color.White,
                    fontSize = 16.sp,
                )
            }
        }
        playback.Panel(Modifier.align(Alignment.CenterEnd).padding(end = 32.dp))
        subtitles.Panel(Modifier.align(Alignment.CenterEnd).padding(end = 32.dp), retriedWithStrictAvc)
    }
}

private val M3U8_EXT_REGEX = Regex("(?i)\\.m3u8($|[/?#&])")
private val M3U8_PATH_SEGMENT_REGEX = Regex("(?i)/m3u8($|[/?#&])")
private val M3U8_QUERY_PARAM_REGEX = Regex(
    "(?i)[?&#](format|type|mime|protocol|ext|stream[_-]?type)=(m3u8|hls|mpegurl|application%2Fvnd\\.apple\\.mpegurl|application%2Fx-mpegurl)($|[&#])",
)
private val MPD_EXT_REGEX = Regex("(?i)\\.mpd($|[/?#&])")
private val MPD_PATH_SEGMENT_REGEX = Regex("(?i)/mpd($|[/?#&])")
private val MPD_QUERY_PARAM_REGEX = Regex("(?i)[?&#](format|type|ext)=mpd($|[&#])")

private val DIRECT_CONTAINER_EXTENSIONS = listOf(
    ".mp4",
    ".m4v",
    ".mov",
    ".flv",
    ".mkv",
    ".webm",
    ".ts",
    ".mp3",
    ".aac",
    ".m4a",
    ".wav",
    ".mpd",
)

private val CONTAINER_OR_MANIFEST_PARSING_ERROR_CODES = setOf(
    "ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED",
    "ERROR_CODE_PARSING_CONTAINER_MALFORMED",
    "ERROR_CODE_PARSING_MANIFEST_MALFORMED",
    "ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED",
)

private fun formatDuration(ms: Long): String {
    val totalSec = (ms / 1_000L).coerceAtLeast(0L)
    val min = totalSec / 60
    val sec = totalSec % 60
    return "%02d:%02d".format(min, sec)
}
