package com.quickscreen.tv.media

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import java.nio.ByteBuffer

/** A private, silent decoder. It never acquires the player surface or touches the active session. */
internal interface DiagnosticCodec : AutoCloseable {
    val hardware: Int
    fun submit(frame: ByteBuffer, ptsUs: Long): Boolean
    fun submitEndOfStream(): Boolean
    val outputEnded: Boolean
    fun takeDecodedPts(): Long?
}

internal class DiagnosticDecoder(
    private val create: (AvcConfig) -> DiagnosticCodec = { AndroidDiagnosticCodec(it) },
    private val clockUs: () -> Long = { System.nanoTime() / 1_000 },
    private val report: (Long, Int, Long, Int) -> Unit,
) : AutoCloseable {
    private var run: Long? = null
    private var decoder: DiagnosticCodec? = null
    private var failed = false
    private var endRequested = false
    private var endQueued = false
    private var lastInputUs = 0L
    private var decoded = 0
    private var totalUs = 0L
    private val pending = linkedSetOf<Long>()

    fun frame(id: Long, data: ByteBuffer) {
        if (id != run) {
            close()
            run = id
        }
        if (failed || endRequested) return
        lastInputUs = clockUs()
        try {
            val codec = decoder ?: create(avcConfig(data) ?: return).also { decoder = it }
            drain(codec)
            val pts = clockUs()
            if (codec.submit(data, pts)) {
                if (pending.size >= 64) pending.remove(pending.first())
                pending.add(pts)
            }
        } catch (_: Exception) {
            // A broken codec must not loop on creation or disrupt normal casting.
            failRun()
        }
    }

    /** The last input is not a cancellation. Some codecs retain reordered frames until EOS. */
    fun finish(id: Long) {
        if (id != run) return
        endRequested = true
        tick()
    }

    fun tick() {
        val codec = decoder ?: return
        try {
            if (clockUs() - lastInputUs >= 1_500_000L) {
                releaseCodec()
                return
            }
            // Retry only while no input slot was available. Never queue EOS twice.
            if (endRequested && !endQueued) endQueued = codec.submitEndOfStream()
            drain(codec)
            if (codec.outputEnded || (endQueued && pending.isEmpty())) releaseCodec()
        } catch (_: Exception) {
            failRun()
        }
    }

    private fun drain(codec: DiagnosticCodec) {
        val before = decoded
        for (i in 0 until 32) {
            if (codec.outputEnded) break
            val pts = codec.takeDecodedPts() ?: break
            if (pending.remove(pts)) {
                decoded++
                totalUs += (clockUs() - pts).coerceAtLeast(0L)
            }
        }
        if (decoded != before) report(checkNotNull(run), decoded, totalUs, codec.hardware)
    }

    private fun failRun() {
        failed = true
        releaseCodec()
    }

    private fun releaseCodec() {
        runCatching { decoder?.close() }
        decoder = null
        pending.clear()
    }

    override fun close() {
        releaseCodec()
        run = null
        decoded = 0
        totalUs = 0
        failed = false
        endRequested = false
        endQueued = false
    }
}

internal data class AvcConfig(val sps: ByteBuffer, val pps: ByteBuffer)

/** Normalize 3- and 4-byte Annex-B prefixes for Android's AVC csd-0 / csd-1. */
internal fun avcConfig(data: ByteBuffer): AvcConfig? {
    var sps: ByteBuffer? = null
    var pps: ByteBuffer? = null
    var nal = -1
    var zeros = 0
    for (index in data.position()..data.limit()) {
        val end = index == data.limit()
        val byte = if (end) -1 else data.get(index).toInt()
        if (end || (byte == 1 && zeros >= 2)) {
            val length = index - zeros - nal
            if (nal >= 0 && length in 2..65536) {
                val type = data.get(nal).toInt() and 31
                if (type == 7 || type == 8) {
                    val slice = data.duplicate().apply {
                        position(nal)
                        limit(nal + length)
                    }
                    val csd = ByteBuffer.allocate(length + 4).apply {
                        putInt(1)
                        put(slice)
                        flip()
                    }
                    if (type == 7) sps = csd else pps = csd
                    if (sps != null && pps != null) return AvcConfig(sps, pps)
                }
            }
            nal = index + 1
        }
        zeros = if (byte == 0) zeros + 1 else 0
    }
    return null
}

// Pre-Q has no hardware acceleration flag. Do not infer hardware from a vendor prefix.
internal fun legacyAvcHardware(name: String): Int = when (name.lowercase()) {
    "omx.google.h264.decoder", "c2.android.avc.decoder" -> 0
    else -> -1
}

private class AndroidDiagnosticCodec(config: AvcConfig) : DiagnosticCodec {
    private val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    private val info = MediaCodec.BufferInfo()
    override val hardware: Int
    override var outputEnded = false
        private set

    init {
        try {
            hardware = runCatching {
                when {
                    Build.VERSION.SDK_INT < 29 -> legacyAvcHardware(codec.name)
                    codec.codecInfo.isHardwareAccelerated -> 1
                    codec.codecInfo.isSoftwareOnly -> 0
                    else -> -1
                }
            }.getOrDefault(-1)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 1280, 720).apply {
                setByteBuffer("csd-0", config.sps)
                setByteBuffer("csd-1", config.pps)
                setInteger(MediaFormat.KEY_FRAME_RATE, 30)
            }
            codec.configure(format, null, null, 0)
            codec.start()
        } catch (ex: Exception) {
            codec.release()
            throw ex
        }
    }

    override fun submit(frame: ByteBuffer, ptsUs: Long): Boolean {
        // Some API 25 devices expose input slots asynchronously after start().
        // Losing the initial IDR invalidates the whole GOP. Wait only on this worker.
        val index = codec.dequeueInputBuffer(50_000)
        if (index < 0) return false
        val size = frame.remaining()
        checkNotNull(codec.getInputBuffer(index)).apply {
            clear()
            put(frame)
        }
        codec.queueInputBuffer(index, 0, size, ptsUs, 0)
        return true
    }

    override fun submitEndOfStream(): Boolean {
        val index = codec.dequeueInputBuffer(0)
        if (index < 0) return false
        codec.queueInputBuffer(index, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        return true
    }

    override fun takeDecodedPts(): Long? {
        val index = codec.dequeueOutputBuffer(info, 0)
        if (index < 0) return null
        outputEnded = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
        codec.releaseOutputBuffer(index, false)
        // The EOS flag may be attached to a real frame or to a separate empty buffer.
        return info.presentationTimeUs.takeIf {
            info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0
        }
    }

    override fun close() = codec.release()
}
