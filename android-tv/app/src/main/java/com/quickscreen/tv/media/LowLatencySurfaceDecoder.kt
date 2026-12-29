package com.quickscreen.tv.media

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import android.view.Surface
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.nio.ByteBuffer
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs

data class SurfaceDecoderStats(
    val decoderName: String? = null,
    val isHardware: Boolean = true,
    val mimeType: String = MediaFormat.MIMETYPE_VIDEO_HEVC,
    val outputWidth: Int = 0,
    val outputHeight: Int = 0,
    val inputFrames: Long = 0L,
    val renderedFrames: Long = 0L,
    val droppedFrames: Long = 0L,
    val keyFrames: Long = 0L,
    val pliRequests: Long = 0L,
    val inputBytes: Long = 0L,
    val avgDecodeMs: Double = 0.0,
    val lastDecodeMs: Double = 0.0,
    val frameIntervalJitterMs: Double = 0.0,
)

internal class DecodeLatencyTracker(private val capacity: Int = 64) {
    private val ptsRing = LongArray(capacity) { Long.MIN_VALUE }
    private val nanoRing = LongArray(capacity)
    private var writeCursor = 0
    private var lastArrivalNs = 0L
    private var avgIntervalMs = 0.0
    var frameIntervalJitterMs: Double = 0.0
        private set
    var avgDecodeMs: Double = 0.0
        private set
    var lastDecodeMs: Double = 0.0
        private set

    @Synchronized
    fun recordEnqueue(ptsUs: Long, nowNs: Long = System.nanoTime()) {
        if (lastArrivalNs > 0L && nowNs > lastArrivalNs) {
            val intervalMs = (nowNs - lastArrivalNs) / 1_000_000.0
            if (intervalMs in 1.0..500.0) {
                if (avgIntervalMs <= 0.0) {
                    avgIntervalMs = intervalMs
                } else {
                    val delta = abs(intervalMs - avgIntervalMs)
                    frameIntervalJitterMs = if (frameIntervalJitterMs <= 0.0) {
                        delta
                    } else {
                        frameIntervalJitterMs * 0.85 + delta * 0.15
                    }
                    avgIntervalMs = avgIntervalMs * 0.9 + intervalMs * 0.1
                }
            }
        }
        lastArrivalNs = nowNs
        ptsRing[writeCursor] = ptsUs
        nanoRing[writeCursor] = nowNs
        writeCursor = (writeCursor + 1) % capacity
    }

    @Synchronized
    fun recordDequeue(ptsUs: Long, nowNs: Long = System.nanoTime()): Double? {
        for (offset in 1..capacity) {
            val idx = (writeCursor - offset + capacity) % capacity
            if (ptsRing[idx] == ptsUs) {
                val startNs = nanoRing[idx]
                ptsRing[idx] = Long.MIN_VALUE
                if (nowNs >= startNs) {
                    val ms = (nowNs - startNs) / 1_000_000.0
                    if (ms in 0.0..2_000.0) {
                        lastDecodeMs = ms
                        avgDecodeMs = if (avgDecodeMs <= 0.0) ms else (avgDecodeMs * 0.85 + ms * 0.15)
                        return ms
                    }
                }
                break
            }
        }
        return null
    }

    @Synchronized
    fun reset() {
        ptsRing.fill(Long.MIN_VALUE)
        nanoRing.fill(0L)
        writeCursor = 0
        lastArrivalNs = 0L
        avgIntervalMs = 0.0
        frameIntervalJitterMs = 0.0
        avgDecodeMs = 0.0
        lastDecodeMs = 0.0
    }
}

internal fun resolveOutputDimensions(
    width: Int,
    height: Int,
    cropLeft: Int?,
    cropRight: Int?,
    cropTop: Int?,
    cropBottom: Int?,
): Pair<Int, Int> {
    if (
        width > 0 &&
        height > 0 &&
        cropLeft != null &&
        cropRight != null &&
        cropTop != null &&
        cropBottom != null &&
        cropLeft >= 0 &&
        cropLeft <= cropRight &&
        cropRight < width &&
        cropTop >= 0 &&
        cropTop <= cropBottom &&
        cropBottom < height
    ) {
        return (cropRight - cropLeft + 1) to (cropBottom - cropTop + 1)
    }
    return width to height
}

internal fun alignVideoDimensions(
    width: Int,
    height: Int,
    widthAlignment: Int = 2,
    heightAlignment: Int = 2,
    minWidth: Int = 64,
    minHeight: Int = 64,
    maxWidth: Int = 4096,
    maxHeight: Int = 4096,
): Pair<Int, Int> {
    val alignedW = alignSingleDimension(width, widthAlignment, minWidth, maxWidth)
    val alignedH = alignSingleDimension(height, heightAlignment, minHeight, maxHeight)
    return alignedW to alignedH
}

private fun alignSingleDimension(
    value: Int,
    alignment: Int,
    minVal: Int,
    maxVal: Int,
): Int {
    val safeAlign = alignment.coerceAtLeast(2)
    val effectiveAlign = if (safeAlign % 2 == 0) safeAlign else safeAlign * 2
    val lo = minVal.coerceAtLeast(effectiveAlign)
    val hi = maxVal.coerceAtLeast(lo)
    val clamped = value.coerceIn(lo, hi)
    val remainder = clamped % effectiveAlign
    if (remainder == 0) return clamped
    val roundedUp = clamped + (effectiveAlign - remainder)
    if (roundedUp <= hi) return roundedUp
    val roundedDown = clamped - remainder
    if (roundedDown >= lo) return roundedDown
    return (hi / effectiveAlign) * effectiveAlign
}

internal data class VideoCodecSpec(
    val widthAlignment: Int = 2,
    val heightAlignment: Int = 2,
    val minWidth: Int = 64,
    val minHeight: Int = 64,
    val maxWidth: Int = 4096,
    val maxHeight: Int = 4096,
    val supportsLowLatency: Boolean = false,
    val supportsAdaptivePlayback: Boolean = false,
)

internal interface DecoderCodec {
    fun listenForRender(listener: (Long, Long) -> Unit) {}
    fun querySpec(mimeType: String): VideoCodecSpec
    fun configure(format: MediaFormat, surface: Surface, enhanced: Boolean)
    fun start()
    fun stop()
    fun release()
    fun dequeueInputBuffer(timeoutUs: Long): Int
    fun getInputBuffer(index: Int): ByteBuffer?
    fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int)
    fun dequeueOutputBuffer(info: MediaCodec.BufferInfo, timeoutUs: Long): Int
    fun releaseOutputBuffer(index: Int, render: Boolean)
    fun releaseOutputBufferAtTime(index: Int, renderTimestampNs: Long) = releaseOutputBuffer(index, true)
    val outputFormat: MediaFormat
    val codecName: String? get() = null
    val isHardwareAccelerated: Boolean get() = true
}

private class MediaCodecAdapter(private val mediaCodec: MediaCodec) : DecoderCodec {
    override fun listenForRender(listener: (Long, Long) -> Unit) {
        mediaCodec.setOnFrameRenderedListener(
            { _, pts, ns -> listener(pts, ns) },
            android.os.Handler(android.os.Looper.getMainLooper()),
        )
    }

    override val codecName: String?
        get() = runCatching { mediaCodec.name }.getOrNull()

    override val isHardwareAccelerated: Boolean
        get() {
            val info = runCatching { mediaCodec.codecInfo }.getOrNull()
            if (info != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                return !info.isSoftwareOnly
            }
            val lower = (codecName ?: "").lowercase(Locale.US)
            return !(
                lower.startsWith("omx.google.") ||
                    lower.startsWith("c2.android.") ||
                    lower.contains(".sw.")
                )
        }
    override fun querySpec(mimeType: String): VideoCodecSpec {
        return runCatching {
            val caps = mediaCodec.codecInfo?.getCapabilitiesForType(mimeType)
            val videoCaps = caps?.videoCapabilities
            val supportsLowLatency = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                caps?.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency) == true
            val supportsAdaptivePlayback =
                caps?.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_AdaptivePlayback) == true
            if (videoCaps != null) {
                val minW = videoCaps.supportedWidths.lower.coerceAtLeast(2)
                val minH = videoCaps.supportedHeights.lower.coerceAtLeast(2)
                val maxW = videoCaps.supportedWidths.upper.coerceAtLeast(minW)
                val maxH = videoCaps.supportedHeights.upper.coerceAtLeast(minH)
                VideoCodecSpec(
                    widthAlignment = videoCaps.widthAlignment.coerceAtLeast(2),
                    heightAlignment = videoCaps.heightAlignment.coerceAtLeast(2),
                    minWidth = minW,
                    minHeight = minH,
                    maxWidth = maxW,
                    maxHeight = maxH,
                    supportsLowLatency = supportsLowLatency,
                    supportsAdaptivePlayback = supportsAdaptivePlayback,
                )
            } else {
                VideoCodecSpec(
                    supportsLowLatency = supportsLowLatency,
                    supportsAdaptivePlayback = supportsAdaptivePlayback,
                )
            }
        }.getOrElse {
            VideoCodecSpec()
        }
    }

    override fun configure(format: MediaFormat, surface: Surface, enhanced: Boolean) {
        mediaCodec.configure(format, surface, null, 0)
    }

    override fun start() = mediaCodec.start()
    override fun stop() = mediaCodec.stop()
    override fun release() = mediaCodec.release()
    override fun dequeueInputBuffer(timeoutUs: Long): Int = mediaCodec.dequeueInputBuffer(timeoutUs)
    override fun getInputBuffer(index: Int): ByteBuffer? = mediaCodec.getInputBuffer(index)
    override fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int) =
        mediaCodec.queueInputBuffer(index, offset, size, presentationTimeUs, flags)

    override fun dequeueOutputBuffer(info: MediaCodec.BufferInfo, timeoutUs: Long): Int =
        mediaCodec.dequeueOutputBuffer(info, timeoutUs)

    override fun releaseOutputBuffer(index: Int, render: Boolean) =
        mediaCodec.releaseOutputBuffer(index, render)

    override fun releaseOutputBufferAtTime(index: Int, renderTimestampNs: Long) =
        mediaCodec.releaseOutputBuffer(index, renderTimestampNs)

    override val outputFormat: MediaFormat
        get() = mediaCodec.outputFormat
}

/**
 * Shared zero-copy hardware video decoder (H.264 / HEVC) bound directly to a SurfaceView Surface.
 *
 * Key guarantees:
 * - Caches the latest codec configuration (SPS/PPS/VPS) so if frames arrive before the SurfaceView
 *   is created, `configureAndStart` replays cached CSD immediately and invokes `onSurfaceReady`.
 * - Separates `BUFFER_FLAG_CODEC_CONFIG` vs `BUFFER_FLAG_KEY_FRAME` cleanly (never setting both
 *   flags on the same MediaCodec buffer).
 * - Aligns negotiated dimensions to codec capabilities (minimum 2x2 for YUV420) and retries with a
 *   minimal baseline `MediaFormat` if enhanced low-latency configuration fails, never propagating
 *   uncaught MediaCodec exceptions onto the UI or event-poll thread.
 * - Dynamically reconfigures on MIME or stream dimension changes and publishes output dimensions
 *   for aspect-ratio letterboxing.
 */
class LowLatencySurfaceDecoder(
    @Volatile var onFirstFrameRendered: ((Boolean) -> Unit)? = null,
    private val surfaceValidator: (Surface) -> Boolean = { it.isValid },
    private val codecFactory: (String) -> MediaCodec? = { mime -> MediaCodec.createDecoderByType(mime) },
    @Volatile var onPliRequested: (() -> Unit)? = null,
) {

    @Volatile
    internal var decoderCodecFactoryForTest: ((String) -> DecoderCodec?)? = null

    @Volatile
    internal var directAudioPositionMs: (() -> Long?)? = null
    @Volatile internal var mirrorSessionActive: (() -> Boolean)? = null

    private data class SyncSample(val audioAheadMs: Long, val sampledNs: Long)
    @Volatile private var directSync: SyncSample? = null

    // Compare on the same instant, including the requested surface delay.
    // A static desktop is not an ever-growing A/V desynchronization.
    internal fun directAudioAheadMs(nowNs: Long = System.nanoTime()): Long? =
        directSync?.takeIf { nowNs - it.sampledNs in 0L..500_000_000L }?.audioAheadMs

    private val lock = Any()
    private val running = AtomicBoolean(false)
    private val firstFrameFlag = AtomicBoolean(false)
    private val consecutiveInputTimeouts = AtomicInteger(0)
    @Volatile
    private var forceBaselineNextStart: Boolean = false
    @Volatile private var codec: DecoderCodec? = null
    private var currentMime: String = MediaFormat.MIMETYPE_VIDEO_HEVC
    private var currentWidth: Int = 1920
    private var currentHeight: Int = 1080
    private var lastRequestedWidth: Int = 1920
    private var lastRequestedHeight: Int = 1080
    private var currentSurface: Surface? = null
    private var drainThread: Thread? = null
    private data class RecoveryTarget(
        val surface: Surface,
        val mime: String,
        val width: Int,
        val height: Int,
    )

    private data class BufferedAnnexBFrame(
        val data: ByteArray,
        val ptsUs: Long,
        val mime: String?,
    )

    private var cachedCsd: ByteArray? = null
    private var cachedCsdMime: String? = null
    private var cachedKeyFrame: ByteArray? = null
    private var cachedKeyFramePtsUs: Long = 0L
    private var cachedKeyFrameMime: String? = null
    private val preSurfacePFrames = ArrayDeque<BufferedAnnexBFrame>()
    private var preSurfacePBytes: Int = 0
    private var preSurfacePFramesOverflowed: Boolean = false
    private var activeCodecHasCsd: Boolean = false
    private var activeCodecHasKeyFrame: Boolean = false
    private var lastReplayableKeyFrame: ByteArray? = null
    private var lastReplayableKeyFramePtsUs: Long = 0L
    private var lastReplayableKeyFrameMime: String? = null

    private val _videoSize = MutableStateFlow(1920 to 1080)
    val videoSize: StateFlow<Pair<Int, Int>> = _videoSize.asStateFlow()

    private val _hasRenderedFirstFrame = MutableStateFlow(false)
    val hasRenderedFirstFrameFlow: StateFlow<Boolean> = _hasRenderedFirstFrame.asStateFlow()

    private val inputFramesCounter = AtomicLong(0L)
    private val renderedFramesCounter = AtomicLong(0L)
    private val droppedFramesCounter = AtomicLong(0L)
    private val keyFramesCounter = AtomicLong(0L)
    private val pliRequestsCounter = AtomicLong(0L)
    private val inputBytesCounter = AtomicLong(0L)
    private val latencyTracker = DecodeLatencyTracker()
    internal val timing = if (com.quickscreen.tv.BuildConfig.DEBUG) DisplayTiming() else null

    @Volatile
    private var activeCodecName: String? = null

    @Volatile
    private var activeCodecIsHardware: Boolean = true

    @Volatile
    var lastRenderedVideoPtsMs: Long = 0L
        private set

    val hasRenderedFirstFrame: Boolean
        get() = _hasRenderedFirstFrame.value

    fun snapshotStats(): SurfaceDecoderStats {
        val (w, h) = _videoSize.value
        val mime = synchronized(lock) { currentMime }
        return SurfaceDecoderStats(
            decoderName = activeCodecName,
            isHardware = activeCodecIsHardware,
            mimeType = mime,
            outputWidth = w,
            outputHeight = h,
            inputFrames = inputFramesCounter.get(),
            renderedFrames = renderedFramesCounter.get(),
            droppedFrames = droppedFramesCounter.get(),
            keyFrames = keyFramesCounter.get(),
            pliRequests = pliRequestsCounter.get(),
            inputBytes = inputBytesCounter.get(),
            avgDecodeMs = latencyTracker.avgDecodeMs,
            lastDecodeMs = latencyTracker.lastDecodeMs,
            frameIntervalJitterMs = latencyTracker.frameIntervalJitterMs,
        )
    }

    private fun resetSessionStats() {
        inputFramesCounter.set(0L)
        renderedFramesCounter.set(0L)
        droppedFramesCounter.set(0L)
        keyFramesCounter.set(0L)
        pliRequestsCounter.set(0L)
        inputBytesCounter.set(0L)
        latencyTracker.reset()
        timing?.reset()
    }

    val hasAttachedSurface: Boolean
        get() = synchronized(lock) { currentSurface != null }

    internal val isRunning: Boolean
        get() = running.get() && synchronized(lock) { codec != null }

    fun configureAndStart(
        surface: Surface,
        mimeType: String,
        width: Int = 1920,
        height: Int = 1080,
        onSurfaceReady: (() -> Unit)? = null,
    ) {
        val (preAlignedW, preAlignedH) = alignVideoDimensions(width, height)
        var notifyFirstFrameCleared = false
        var started = false
        var requestPli = false
        synchronized(lock) {
            if (codec != null && currentSurface === surface && currentMime == mimeType &&
                running.get() &&
                (
                    (currentWidth == preAlignedW && currentHeight == preAlignedH) ||
                        (lastRequestedWidth == width && lastRequestedHeight == height)
                    )
            ) {
                return
            }
            releaseCodecOnlyLocked()
            currentSurface = surface
            currentMime = mimeType
            lastRequestedWidth = width
            lastRequestedHeight = height
            currentWidth = preAlignedW
            currentHeight = preAlignedH
            _videoSize.value = preAlignedW to preAlignedH
            notifyFirstFrameCleared = updateFirstFrameLocked(false)

            val initialDecoder = createDecoderCodec(mimeType)
            if (initialDecoder == null) {
                Log.w(TAG, "MediaCodec unavailable for $mimeType ${preAlignedW}x${preAlignedH}")
                return@synchronized
            }

            val spec = runCatching { initialDecoder.querySpec(mimeType) }.getOrElse { VideoCodecSpec() }
            val (alignedW, alignedH) = alignVideoDimensions(
                width = width,
                height = height,
                widthAlignment = spec.widthAlignment,
                heightAlignment = spec.heightAlignment,
                minWidth = spec.minWidth,
                minHeight = spec.minHeight,
                maxWidth = spec.maxWidth,
                maxHeight = spec.maxHeight,
            )
            currentWidth = alignedW
            currentHeight = alignedH
            _videoSize.value = alignedW to alignedH

            val activeDecoder = tryStartCodec(
                initialDecoder = initialDecoder,
                surface = surface,
                mimeType = mimeType,
                alignedW = alignedW,
                alignedH = alignedH,
                spec = spec,
            )
            if (activeDecoder == null) {
                codec = null
                running.set(false)
                return@synchronized
            }

            codec = activeDecoder
            timing?.let { tracker ->
                runCatching {
                    activeDecoder.listenForRender { pts, ns ->
                        if (activeDecoder === codec) tracker.rendered(pts, ns)
                    }
                }
            }
            activeCodecHasCsd = false
            activeCodecHasKeyFrame = false
            consecutiveInputTimeouts.set(0)
            running.set(true)
            started = true

            drainThread = Thread({ drainOutputLoop(activeDecoder) }, "qs-video-drain").apply {
                priority = Thread.MAX_PRIORITY
                isDaemon = true
                start()
            }

            // Replay cached CSD if it matches the active codec MIME
            val csd = cachedCsd
            if (csd != null && (cachedCsdMime == null || cachedCsdMime == mimeType)) {
                queueBufferLocked(activeDecoder, csd, 0L, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
            }
            val kf = cachedKeyFrame
            if (kf != null && (cachedKeyFrameMime == null || cachedKeyFrameMime == mimeType)) {
                if (queueBufferLocked(activeDecoder, kf, cachedKeyFramePtsUs, MediaCodec.BUFFER_FLAG_KEY_FRAME)) {
                    cachedKeyFrame = null
                    cachedKeyFramePtsUs = 0L
                    cachedKeyFrameMime = null
                    for (frame in preSurfacePFrames) {
                        if (frame.mime == null || frame.mime == mimeType) {
                            if (!queueBufferLocked(activeDecoder, frame.data, frame.ptsUs, 0)) {
                                requestPli = true
                                break
                            }
                        }
                    }
                    if (preSurfacePFramesOverflowed) {
                        requestPli = true
                    }
                    clearPreSurfacePFramesLocked()
                } else if (running.get()) {
                    Log.w(TAG, "Failed to queue cached keyframe (${kf.size} bytes) after retries; requesting PLI")
                    requestPli = true
                }
            }
            Log.i(
                TAG,
                "LowLatencySurfaceDecoder started: $mimeType requested=${width}x${height} aligned=${alignedW}x${alignedH}",
            )
        }
        if (notifyFirstFrameCleared) {
            onFirstFrameRendered?.invoke(false)
        }
        if (started) {
            onSurfaceReady?.invoke()
        }
        if (requestPli) {
            onPliRequested?.invoke()
        }
    }

    /**
     * Non-destructive geometry/MIME hint for AirPlay Mirroring.
     *
     * When a hardware decoder is already running on the same MIME type, updates geometry hints
     * without tearing down MediaCodec, clearing cached CSD/keyframes, or resetting first-frame state,
     * allowing adaptive playback / in-band SPS changes to transition smoothly.
     */
    fun notifyStreamGeometryHint(mimeType: String, width: Int, height: Int) {
        val hasDims = width > 0 && height > 0
        val (alignedW, alignedH) = if (hasDims) {
            alignVideoDimensions(width, height)
        } else {
            currentWidth to currentHeight
        }
        val targetW = if (hasDims) width else lastRequestedWidth
        val targetH = if (hasDims) height else lastRequestedHeight
        val surfaceToStart: Surface? = synchronized(lock) {
            if (codec != null && running.get() && currentMime == mimeType) {
                if (hasDims) {
                    lastRequestedWidth = width
                    lastRequestedHeight = height
                    if (!_hasRenderedFirstFrame.value) {
                        _videoSize.value = alignedW to alignedH
                    }
                }
                return@synchronized null
            }

            if (cachedCsdMime != null && cachedCsdMime != mimeType) {
                cachedCsd = null
                cachedCsdMime = null
            }
            if (cachedKeyFrameMime != null && cachedKeyFrameMime != mimeType) {
                cachedKeyFrame = null
                cachedKeyFramePtsUs = 0L
                cachedKeyFrameMime = null
                clearPreSurfacePFramesLocked()
            }

            val surface = currentSurface
            val validSurface = surface != null && surfaceValidator(surface)
            if (!validSurface) {
                currentMime = mimeType
                if (hasDims) {
                    lastRequestedWidth = width
                    lastRequestedHeight = height
                    currentWidth = alignedW
                    currentHeight = alignedH
                }
            }
            if (hasDims) {
                _videoSize.value = alignedW to alignedH
            }
            if (validSurface) surface else null
        }
        if (surfaceToStart != null) {
            configureAndStart(surfaceToStart, mimeType, targetW, targetH)
        }
    }

    /**
     * Reconfigures or restarts active decoder if stream MIME/dimensions changed or codec was stopped
     * while a valid Surface remains attached.
     */
    fun updateStreamFormat(mimeType: String, width: Int, height: Int) {
        val (alignedW, alignedH) = alignVideoDimensions(width, height)
        val surfaceToRebind: Surface? = synchronized(lock) {
            val surface = currentSurface
            val needsStart = codec == null || !running.get()
            val mimeChanged = currentMime != mimeType
            val sizeChanged = (currentWidth != alignedW || currentHeight != alignedH) &&
                (lastRequestedWidth != width || lastRequestedHeight != height)
            val formatChanged = mimeChanged || sizeChanged
            if (mimeChanged) {
                if (cachedCsdMime != null && cachedCsdMime != mimeType) {
                    cachedCsd = null
                    cachedCsdMime = null
                }
                if (cachedKeyFrameMime != null && cachedKeyFrameMime != mimeType) {
                    cachedKeyFrame = null
                    cachedKeyFramePtsUs = 0L
                    cachedKeyFrameMime = null
                    clearPreSurfacePFramesLocked()
                }
            } else if (sizeChanged) {
                cachedCsd = null
                cachedCsdMime = null
                cachedKeyFrame = null
                cachedKeyFramePtsUs = 0L
                cachedKeyFrameMime = null
                clearPreSurfacePFramesLocked()
            }
            if (formatChanged && surface == null) {
                currentMime = mimeType
                currentWidth = alignedW
                currentHeight = alignedH
                lastRequestedWidth = width
                lastRequestedHeight = height
            }
            if (surface == null || needsStart || formatChanged) {
                _videoSize.value = alignedW to alignedH
            }
            if (surface != null && (needsStart || formatChanged)) {
                surface
            } else {
                null
            }
        }
        if (surfaceToRebind != null && surfaceValidator(surfaceToRebind)) {
            configureAndStart(surfaceToRebind, mimeType, width, height)
        }
    }

    /**
     * Restarts MediaCodec on the active Surface using the last cached CSD and replayable keyframe
     * when the user triggers manual recovery during AirPlay Mirroring.
     */
    fun requestAirPlayMirrorRecovery(): Boolean {
        val target: RecoveryTarget? = synchronized(lock) {
            val surface = currentSurface ?: return@synchronized null
            if (!surfaceValidator(surface)) return@synchronized null
            val csd = cachedCsd ?: return@synchronized null
            val kf = lastReplayableKeyFrame ?: return@synchronized null
            if (csd.isEmpty() || kf.isEmpty()) return@synchronized null
            val mime = cachedCsdMime ?: lastReplayableKeyFrameMime ?: currentMime
            if (lastReplayableKeyFrameMime != null && lastReplayableKeyFrameMime != mime) {
                return@synchronized null
            }
            cachedKeyFrame = kf.copyOf()
            cachedKeyFramePtsUs = lastReplayableKeyFramePtsUs
            cachedKeyFrameMime = mime
            clearPreSurfacePFramesLocked()
            val w = lastRequestedWidth
            val h = lastRequestedHeight
            releaseCodecOnlyLocked()
            RecoveryTarget(surface = surface, mime = mime, width = w, height = h)
        }
        if (target == null) return false
        configureAndStart(target.surface, target.mime, target.width, target.height)
        return isRunning
    }

    private fun createDecoderCodec(mimeType: String): DecoderCodec? {
        decoderCodecFactoryForTest?.let { factory ->
            return runCatching { factory(mimeType) }
                .onFailure { e -> Log.e(TAG, "Test codec factory failed for $mimeType: ${e.message}", e) }
                .getOrNull()
        }
        return runCatching { codecFactory(mimeType)?.let(::MediaCodecAdapter) }
            .onFailure { e -> Log.e(TAG, "MediaCodec.createDecoderByType($mimeType) failed: ${e.message}", e) }
            .getOrNull()
    }

    internal fun buildVideoFormat(
        mimeType: String,
        width: Int,
        height: Int,
        enhanced: Boolean,
        supportsLowLatency: Boolean,
    ): MediaFormat {
        val format = MediaFormat.createVideoFormat(mimeType, width, height) ?: MediaFormat()
        if (enhanced) {
            // Real-time scheduling also works on API 24–29 without FEATURE_LowLatency.
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, 60)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && supportsLowLatency) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
        }
        return format
    }

    private fun tryStartCodec(
        initialDecoder: DecoderCodec,
        surface: Surface,
        mimeType: String,
        alignedW: Int,
        alignedH: Int,
        spec: VideoCodecSpec,
    ): DecoderCodec? {
        if (forceBaselineNextStart) {
            forceBaselineNextStart = false
            val baselineFormat = buildVideoFormat(
                mimeType = mimeType,
                width = alignedW,
                height = alignedH,
                enhanced = false,
                supportsLowLatency = false,
            )
            val baselineError = runCatching {
                initialDecoder.configure(baselineFormat, surface, enhanced = false)
                initialDecoder.start()
            }.exceptionOrNull()
            if (baselineError == null) {
                activeCodecName = initialDecoder.codecName
                activeCodecIsHardware = initialDecoder.isHardwareAccelerated
                Log.i(TAG, "Started MediaCodec directly with baseline format: $mimeType ${alignedW}x${alignedH}")
                return initialDecoder
            }
            Log.e(
                TAG,
                "Direct baseline MediaCodec configure/start failed for $mimeType ${alignedW}x${alignedH}: " +
                    "${baselineError.javaClass.simpleName}: ${baselineError.message}",
                baselineError,
            )
            runCatching { initialDecoder.release() }
            return null
        }

        // Attempt 1: enhanced low-latency format (API 30+ KEY_LOW_LATENCY + KEY_PRIORITY when supported)
        val enhancedFormat = buildVideoFormat(
            mimeType = mimeType,
            width = alignedW,
            height = alignedH,
            enhanced = true,
            supportsLowLatency = spec.supportsLowLatency,
        )
        val firstError = runCatching {
            initialDecoder.configure(enhancedFormat, surface, enhanced = true)
            initialDecoder.start()
        }.exceptionOrNull()
        if (firstError == null) {
            activeCodecName = initialDecoder.codecName
            activeCodecIsHardware = initialDecoder.isHardwareAccelerated
            return initialDecoder
        }

        Log.w(
            TAG,
            "Enhanced MediaCodec configure/start failed for $mimeType ${alignedW}x${alignedH} " +
                "(${firstError.javaClass.simpleName}: ${firstError.message}); retrying with baseline format",
        )
        runCatching { initialDecoder.release() }

        // Attempt 2: fresh codec with minimal baseline format (NO optional/vendor keys)
        val fallbackDecoder = createDecoderCodec(mimeType)
        if (fallbackDecoder == null) {
            Log.e(TAG, "Fallback MediaCodec unavailable for $mimeType ${alignedW}x${alignedH}")
            return null
        }
        val baselineFormat = buildVideoFormat(
            mimeType = mimeType,
            width = alignedW,
            height = alignedH,
            enhanced = false,
            supportsLowLatency = false,
        )
        val secondError = runCatching {
            fallbackDecoder.configure(baselineFormat, surface, enhanced = false)
            fallbackDecoder.start()
        }.exceptionOrNull()
        if (secondError == null) {
            activeCodecName = fallbackDecoder.codecName
            activeCodecIsHardware = fallbackDecoder.isHardwareAccelerated
            Log.i(TAG, "Recovered MediaCodec with baseline format: $mimeType ${alignedW}x${alignedH}")
            return fallbackDecoder
        }

        Log.e(
            TAG,
            "Baseline MediaCodec configure/start failed for $mimeType ${alignedW}x${alignedH}: " +
                "${secondError.javaClass.simpleName}: ${secondError.message}",
            secondError,
        )
        runCatching { fallbackDecoder.release() }
        return null
    }

    fun submitAnnexBFrame(
        nalBytes: ByteArray,
        ptsUs: Long,
        isCodecConfig: Boolean = false,
        isKeyFrame: Boolean = false,
        mimeHint: String? = null,
    ) {
        if (nalBytes.isEmpty()) return

        var reconfigureTarget: Triple<Surface, Int, Int>? = null
        synchronized(lock) {
            // Always cache pure CSD packets even if the SurfaceView hasn't mounted yet!
            if (isCodecConfig && !isKeyFrame) {
                cachedCsd = nalBytes.copyOf()
                cachedCsdMime = mimeHint ?: currentMime
            }
            if (isKeyFrame && !isCodecConfig) {
                lastReplayableKeyFrame = nalBytes.copyOf()
                lastReplayableKeyFramePtsUs = ptsUs
                lastReplayableKeyFrameMime = mimeHint ?: currentMime
            }

            val surface = currentSurface
            if (
                mimeHint != null &&
                surface != null &&
                codec != null &&
                running.get() &&
                currentMime != mimeHint
            ) {
                reconfigureTarget = Triple(surface, lastRequestedWidth, lastRequestedHeight)
            } else if (
                isKeyFrame &&
                !isCodecConfig &&
                (codec == null || !running.get() || !_hasRenderedFirstFrame.value)
            ) {
                cachedKeyFrame = nalBytes.copyOf()
                cachedKeyFramePtsUs = ptsUs
                cachedKeyFrameMime = mimeHint ?: currentMime
                clearPreSurfacePFramesLocked()
            } else if (
                (codec == null || !running.get()) &&
                !isCodecConfig &&
                !isKeyFrame &&
                cachedKeyFrame != null
            ) {
                if (cachedKeyFrameMime == null || mimeHint == null || cachedKeyFrameMime == mimeHint) {
                    if (
                        !preSurfacePFramesOverflowed &&
                        preSurfacePFrames.size < MAX_PRE_SURFACE_P_FRAMES &&
                        preSurfacePBytes + nalBytes.size <= MAX_PRE_SURFACE_P_BYTES
                    ) {
                        preSurfacePFrames.addLast(BufferedAnnexBFrame(nalBytes.copyOf(), ptsUs, mimeHint))
                        preSurfacePBytes += nalBytes.size
                    } else {
                        preSurfacePFramesOverflowed = true
                    }
                }
            }
        }

        var reconfigured = false
        reconfigureTarget?.let { (surface, reqW, reqH) ->
            if (surfaceValidator(surface) && mimeHint != null) {
                configureAndStart(surface, mimeHint, reqW, reqH)
                reconfigured = true
            }
        }

        var requestPli = false
        var shouldAutoRecover = false
        synchronized(lock) {
            if (reconfigured && isCodecConfig && !isKeyFrame) {
                return
            }
            if (
                reconfigured &&
                isKeyFrame &&
                !isCodecConfig &&
                (codec == null || !running.get() || !_hasRenderedFirstFrame.value)
            ) {
                cachedKeyFrame = nalBytes.copyOf()
                cachedKeyFramePtsUs = ptsUs
                cachedKeyFrameMime = mimeHint ?: currentMime
                clearPreSurfacePFramesLocked()
            }
            val decoder = codec ?: return
            if (!running.get()) return
            // Drop orphan P-frames before any keyframe is queued so MediaTek MtkOmxVdec
            // never crashes on uninitialized P-slices.
            if (!isCodecConfig && !isKeyFrame && !activeCodecHasKeyFrame) {
                return
            }
            if (isKeyFrame && !isCodecConfig && !activeCodecHasCsd) {
                val csd = cachedCsd
                if (csd != null && (cachedCsdMime == null || cachedCsdMime == currentMime)) {
                    queueBufferLocked(decoder, csd, 0L, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
                }
            }
            // Strictly separate CODEC_CONFIG vs KEY_FRAME flags per Android MediaCodec contract
            val flags = when {
                isCodecConfig && !isKeyFrame -> MediaCodec.BUFFER_FLAG_CODEC_CONFIG
                isKeyFrame -> MediaCodec.BUFFER_FLAG_KEY_FRAME
                else -> 0
            }
            val queued = queueBufferLocked(decoder, nalBytes, ptsUs, flags)
            val isCsdFlags = (flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
            if (!queued && !isCsdFlags && running.get()) {
                droppedFramesCounter.incrementAndGet()
                pliRequestsCounter.incrementAndGet()
                Log.w(TAG, "Dropped non-CSD video frame after retries (keyFrame=$isKeyFrame, bytes=${nalBytes.size}); requesting PLI")
                requestPli = true
                val timeouts = consecutiveInputTimeouts.incrementAndGet()
                if (timeouts >= WEDGED_INPUT_TIMEOUT_THRESHOLD) {
                    consecutiveInputTimeouts.set(0)
                    shouldAutoRecover = true
                }
            }
        }
        if (shouldAutoRecover) {
            Log.w(
                TAG,
                "Auto-recovering wedged MediaCodec after $WEDGED_INPUT_TIMEOUT_THRESHOLD consecutive input timeouts",
            )
            forceBaselineNextStart = true
            requestAirPlayMirrorRecovery()
        }
        if (requestPli) {
            onPliRequested?.invoke()
        }
    }

    fun clearCachedCsd() {
        val notifyCleared = synchronized(lock) {
            clearCachedMediaLocked()
            lastRenderedVideoPtsMs = 0L
            updateFirstFrameLocked(false)
        }
        if (notifyCleared) {
            onFirstFrameRendered?.invoke(false)
        }
    }

    /**
     * Stops and releases MediaCodec while keeping [currentSurface] intact (if still valid),
     * so Compose's mounted SurfaceView does not lose its Surface across session handoffs (E2).
     */
    fun stopDecodingPreservingSurface(clearCsd: Boolean = true) {
        var notifyCleared = false
        synchronized(lock) {
            releaseCodecOnlyLocked()
            val surface = currentSurface
            if (surface != null && !surfaceValidator(surface)) {
                currentSurface = null
            }
            if (clearCsd) {
                clearCachedMediaLocked()
                lastRenderedVideoPtsMs = 0L
                notifyCleared = updateFirstFrameLocked(false)
            }
        }
        if (notifyCleared) {
            onFirstFrameRendered?.invoke(false)
        }
    }

    fun release(clearCsd: Boolean = false) {
        var notifyCleared = false
        synchronized(lock) {
            releaseCodecOnlyLocked()
            currentSurface = null
            if (clearCsd) {
                clearCachedMediaLocked()
                lastRenderedVideoPtsMs = 0L
                notifyCleared = updateFirstFrameLocked(false)
            }
        }
        if (notifyCleared) {
            onFirstFrameRendered?.invoke(false)
        }
    }

    private fun clearPreSurfacePFramesLocked() {
        preSurfacePFrames.clear()
        preSurfacePBytes = 0
        preSurfacePFramesOverflowed = false
    }

    private fun clearCachedMediaLocked() {
        cachedCsd = null
        cachedCsdMime = null
        cachedKeyFrame = null
        cachedKeyFramePtsUs = 0L
        cachedKeyFrameMime = null
        clearPreSurfacePFramesLocked()
        lastReplayableKeyFrame = null
        lastReplayableKeyFramePtsUs = 0L
        lastReplayableKeyFrameMime = null
        resetSessionStats()
    }

    internal fun attachSurfaceForTest(surface: Surface) = synchronized(lock) {
        currentSurface = surface
    }

    internal fun notifyFrameRenderedForTest(ptsMs: Long) {
        lastRenderedVideoPtsMs = ptsMs
        if (updateFirstFrameLocked(true)) {
            onFirstFrameRendered?.invoke(true)
        }
    }

    private fun updateFirstFrameLocked(rendered: Boolean): Boolean {
        if (!rendered) directSync = null
        val changed = firstFrameFlag.getAndSet(rendered) != rendered
        _hasRenderedFirstFrame.value = rendered
        return changed
    }

    private fun queueBufferLocked(decoder: DecoderCodec, data: ByteArray, ptsUs: Long, flags: Int): Boolean {
        val isCsd = (flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
        val isKeyFrame = (flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
        val maxAttempts = if (isCsd || isKeyFrame) 25 else 20
        try {
            var inputIndex = -1
            for (attempt in 0 until maxAttempts) {
                if (!running.get()) break
                inputIndex = decoder.dequeueInputBuffer(10_000)
                if (inputIndex >= 0) break
            }
            if (inputIndex >= 0) {
                val inputBuffer = decoder.getInputBuffer(inputIndex) ?: return false
                inputBuffer.clear()
                if (data.size > inputBuffer.capacity()) {
                    Log.w(TAG, "Frame size ${data.size} exceeds MediaCodec input buffer ${inputBuffer.capacity()}, dropping")
                    return false
                }
                inputBuffer.put(data)
                if (!isCsd) {
                    inputFramesCounter.incrementAndGet()
                    inputBytesCounter.addAndGet(data.size.toLong())
                    if (isKeyFrame) {
                        keyFramesCounter.incrementAndGet()
                    }
                    latencyTracker.recordEnqueue(ptsUs)
                    timing?.queue(ptsUs)
                }
                decoder.queueInputBuffer(inputIndex, 0, data.size, ptsUs, flags)
                consecutiveInputTimeouts.set(0)
                if (isCsd) {
                    activeCodecHasCsd = true
                }
                if (isKeyFrame) {
                    activeCodecHasKeyFrame = true
                }
                return true
            }
            return false
        } catch (e: Exception) {
            Log.w(TAG, "submitAnnexBFrame dropped frame: ${e.message}")
            return false
        }
    }

    private fun releaseCodecOnlyLocked() {
        running.set(false)
        consecutiveInputTimeouts.set(0)
        activeCodecHasCsd = false
        activeCodecHasKeyFrame = false
        val thread = drainThread
        drainThread = null
        thread?.interrupt()
        codec?.let { dec ->
            runCatching { dec.stop() }
            runCatching { dec.release() }
        }
        codec = null
    }

    private fun drainOutputLoop(decoder: DecoderCodec) {
        var info = MediaCodec.BufferInfo()
        var spare = MediaCodec.BufferInfo()
        var pending: Int? = null
        var skipped = 0
        var mirrorPtsUs: Long? = null
        var mirrorTargetNs = 0L
        while (running.get() && !Thread.currentThread().isInterrupted) {
            try {
                val outIndex = pending ?: decoder.dequeueOutputBuffer(info, 10_000)
                pending = null
                when {
                    outIndex >= 0 -> {
                        consecutiveInputTimeouts.set(0)
                        val frameMs = info.presentationTimeUs / 1_000L
                        val mirror = mirrorSessionActive?.invoke() == true
                        val audioMs = if (mirror) null else directAudioPositionMs?.invoke()?.takeIf { frameMs - it in -1_999L..499L }
                        // Only skip decoded pictures with a newer, due replacement.
                        // Never drop encoded references or the final static desktop.
                        val skipLimit = when {
                            mirror && mirrorTargetNs - System.nanoTime() < 65_000_000L -> 0
                            audioMs == null -> 3
                            frameMs < audioMs - 40L -> 8
                            else -> 0
                        }
                        // Never wait for a future frame. A zero-time poll can also consume a
                        // format change, which must be processed on the following iteration.
                        if (hasRenderedFirstFrame && skipped < skipLimit && info.flags == 0) {
                            val next = decoder.dequeueOutputBuffer(spare, 0)
                            if (next != MediaCodec.INFO_TRY_AGAIN_LATER) pending = next
                        }
                        val superseded = (pending ?: -1) >= 0 &&
                            spare.flags and (MediaCodec.BUFFER_FLAG_END_OF_STREAM or MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                            spare.presentationTimeUs > info.presentationTimeUs &&
                            (audioMs == null || spare.presentationTimeUs / 1_000L <= audioMs + 16L)
                        if (superseded) {
                            decoder.releaseOutputBuffer(outIndex, false)
                            timing?.skip(info.presentationTimeUs)
                            skipped++
                            val old = info
                            info = spare
                            spare = old
                            continue
                        }
                        skipped = 0
                        renderedFramesCounter.incrementAndGet()
                        latencyTracker.recordDequeue(info.presentationTimeUs)
                        lastRenderedVideoPtsMs = frameMs
                        val becameReady = updateFirstFrameLocked(true)
                        val releaseNs = System.nanoTime()
                        timing?.release(info.presentationTimeUs, releaseNs)
                        // Let the surface schedule slightly early video. Cap the
                        // horizon so an audio stall cannot pin the decoder queue.
                        val leadMs = if (audioMs == null) 0L else (frameMs - audioMs).coerceIn(0L, 40L)
                        directSync = audioMs?.let { SyncSample(it + leadMs - frameMs, releaseNs) }
                        // Schedule short AirPlay bursts on the Surface clock. Bound
                        // outstanding work and rebase after idle or a PTS reset.
                        val targetNs = if (mirror) {
                            val deltaUs = mirrorPtsUs?.let { info.presentationTimeUs - it } ?: 0L
                            mirrorPtsUs = info.presentationTimeUs
                            val stepUs = if (mirrorTargetNs > releaseNs + 25_000_000L) 16_000L else 50_000L
                            mirrorTargetNs = if (deltaUs in 1L..100_000L) {
                                (mirrorTargetNs + minOf(deltaUs, stepUs) * 1_000L)
                                    .coerceIn(releaseNs, releaseNs + 85_000_000L)
                            } else releaseNs
                            mirrorTargetNs
                        } else {
                            mirrorPtsUs = null
                            releaseNs + leadMs * 1_000_000L
                        }
                        decoder.releaseOutputBufferAtTime(outIndex, targetNs)
                        if ((pending ?: -1) >= 0) {
                            val old = info
                            info = spare
                            spare = old
                        }
                        if (becameReady) {
                            onFirstFrameRendered?.invoke(true)
                        }
                    }
                    outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFmt = decoder.outputFormat
                        val rawW = outFmt.getInteger(MediaFormat.KEY_WIDTH)
                        val rawH = outFmt.getInteger(MediaFormat.KEY_HEIGHT)
                        val cropLeft = if (outFmt.containsKey("crop-left")) outFmt.getInteger("crop-left") else null
                        val cropRight = if (outFmt.containsKey("crop-right")) outFmt.getInteger("crop-right") else null
                        val cropTop = if (outFmt.containsKey("crop-top")) outFmt.getInteger("crop-top") else null
                        val cropBottom = if (outFmt.containsKey("crop-bottom")) outFmt.getInteger("crop-bottom") else null
                        val (w, h) = resolveOutputDimensions(
                            width = rawW,
                            height = rawH,
                            cropLeft = cropLeft,
                            cropRight = cropRight,
                            cropTop = cropTop,
                            cropBottom = cropBottom,
                        )
                        if (w > 0 && h > 0) {
                            _videoSize.value = w to h
                            Log.i(TAG, "Decoder output format changed: ${w}x${h} (raw=${rawW}x${rawH})")
                        }
                    }
                }
            } catch (_: InterruptedException) {
                break
            } catch (e: Exception) {
                if (running.get()) {
                    Log.w(TAG, "Output drain error: ${e.message}")
                }
                break
            }
        }
    }

    companion object {
        private const val TAG = "LowLatencyDecoder"
        private const val MAX_PRE_SURFACE_P_FRAMES = 24
        private const val MAX_PRE_SURFACE_P_BYTES = 1_572_864
        private const val WEDGED_INPUT_TIMEOUT_THRESHOLD = 8
    }
}
