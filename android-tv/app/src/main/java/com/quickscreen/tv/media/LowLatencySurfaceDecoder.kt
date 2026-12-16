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
import java.util.concurrent.atomic.AtomicBoolean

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
)

internal interface DecoderCodec {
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
    val outputFormat: MediaFormat
}

private class MediaCodecAdapter(private val mediaCodec: MediaCodec) : DecoderCodec {
    override fun querySpec(mimeType: String): VideoCodecSpec {
        return runCatching {
            val caps = mediaCodec.codecInfo?.getCapabilitiesForType(mimeType)
            val videoCaps = caps?.videoCapabilities
            val supportsLowLatency = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                caps?.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency) == true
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
                )
            } else {
                VideoCodecSpec(supportsLowLatency = supportsLowLatency)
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
) {

    @Volatile
    internal var decoderCodecFactoryForTest: ((String) -> DecoderCodec?)? = null

    private val lock = Any()
    private val running = AtomicBoolean(false)
    private val firstFrameFlag = AtomicBoolean(false)
    private var codec: DecoderCodec? = null
    private var currentMime: String = MediaFormat.MIMETYPE_VIDEO_HEVC
    private var currentWidth: Int = 1920
    private var currentHeight: Int = 1080
    private var lastRequestedWidth: Int = 1920
    private var lastRequestedHeight: Int = 1080
    private var currentSurface: Surface? = null
    private var drainThread: Thread? = null
    private var cachedCsd: ByteArray? = null
    private var cachedCsdMime: String? = null

    private val _videoSize = MutableStateFlow(1920 to 1080)
    val videoSize: StateFlow<Pair<Int, Int>> = _videoSize.asStateFlow()

    private val _hasRenderedFirstFrame = MutableStateFlow(false)
    val hasRenderedFirstFrameFlow: StateFlow<Boolean> = _hasRenderedFirstFrame.asStateFlow()

    @Volatile
    var lastRenderedVideoPtsMs: Long = 0L
        private set

    val hasRenderedFirstFrame: Boolean
        get() = _hasRenderedFirstFrame.value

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
                supportsLowLatency = spec.supportsLowLatency,
            )
            if (activeDecoder == null) {
                codec = null
                running.set(false)
                return@synchronized
            }

            codec = activeDecoder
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
            val formatChanged = currentMime != mimeType ||
                (
                    (currentWidth != alignedW || currentHeight != alignedH) &&
                        (lastRequestedWidth != width || lastRequestedHeight != height)
                    )
            if (formatChanged) {
                cachedCsd = null
                cachedCsdMime = null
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

    private fun buildVideoFormat(
        mimeType: String,
        width: Int,
        height: Int,
        enhanced: Boolean,
        supportsLowLatency: Boolean,
    ): MediaFormat {
        val format = MediaFormat.createVideoFormat(mimeType, width, height) ?: MediaFormat()
        if (enhanced) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && supportsLowLatency) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time priority
            format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            format.setInteger("vendor.amlogic.low-latency", 1)
            format.setInteger("vendor.rk.low-latency", 1)
        }
        return format
    }

    private fun tryStartCodec(
        initialDecoder: DecoderCodec,
        surface: Surface,
        mimeType: String,
        alignedW: Int,
        alignedH: Int,
        supportsLowLatency: Boolean,
    ): DecoderCodec? {
        // Attempt 1: enhanced low-latency format (supported KEY_LOW_LATENCY + priority + vendor hints)
        val enhancedFormat = buildVideoFormat(
            mimeType = mimeType,
            width = alignedW,
            height = alignedH,
            enhanced = true,
            supportsLowLatency = supportsLowLatency,
        )
        val firstError = runCatching {
            initialDecoder.configure(enhancedFormat, surface, enhanced = true)
            initialDecoder.start()
        }.exceptionOrNull()
        if (firstError == null) {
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

        // Always cache pure CSD packets even if the SurfaceView hasn't mounted yet!
        if (isCodecConfig && !isKeyFrame) {
            synchronized(lock) {
                cachedCsd = nalBytes.copyOf()
                cachedCsdMime = mimeHint ?: currentMime
            }
        }

        synchronized(lock) {
            val decoder = codec ?: return
            if (!running.get()) return
            // Strictly separate CODEC_CONFIG vs KEY_FRAME flags per Android MediaCodec contract
            val flags = when {
                isCodecConfig && !isKeyFrame -> MediaCodec.BUFFER_FLAG_CODEC_CONFIG
                isKeyFrame -> MediaCodec.BUFFER_FLAG_KEY_FRAME
                else -> 0
            }
            queueBufferLocked(decoder, nalBytes, ptsUs, flags)
        }
    }

    fun clearCachedCsd() {
        val notifyCleared = synchronized(lock) {
            cachedCsd = null
            cachedCsdMime = null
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
                cachedCsd = null
                cachedCsdMime = null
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
                cachedCsd = null
                cachedCsdMime = null
                lastRenderedVideoPtsMs = 0L
                notifyCleared = updateFirstFrameLocked(false)
            }
        }
        if (notifyCleared) {
            onFirstFrameRendered?.invoke(false)
        }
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
        val changed = firstFrameFlag.getAndSet(rendered) != rendered
        _hasRenderedFirstFrame.value = rendered
        return changed
    }

    private fun queueBufferLocked(decoder: DecoderCodec, data: ByteArray, ptsUs: Long, flags: Int) {
        try {
            val inputIndex = decoder.dequeueInputBuffer(10_000)
            if (inputIndex >= 0) {
                val inputBuffer = decoder.getInputBuffer(inputIndex) ?: return
                inputBuffer.clear()
                if (data.size > inputBuffer.capacity()) {
                    Log.w(TAG, "Frame size ${data.size} exceeds MediaCodec input buffer ${inputBuffer.capacity()}, dropping")
                    return
                }
                inputBuffer.put(data)
                decoder.queueInputBuffer(inputIndex, 0, data.size, ptsUs, flags)
            }
        } catch (e: Exception) {
            Log.w(TAG, "submitAnnexBFrame dropped frame: ${e.message}")
        }
    }

    private fun releaseCodecOnlyLocked() {
        running.set(false)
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
        val info = MediaCodec.BufferInfo()
        while (running.get() && !Thread.currentThread().isInterrupted) {
            try {
                val outIndex = decoder.dequeueOutputBuffer(info, 10_000)
                when {
                    outIndex >= 0 -> {
                        lastRenderedVideoPtsMs = info.presentationTimeUs / 1_000L
                        val becameReady = updateFirstFrameLocked(true)
                        decoder.releaseOutputBuffer(outIndex, true)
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
    }
}
