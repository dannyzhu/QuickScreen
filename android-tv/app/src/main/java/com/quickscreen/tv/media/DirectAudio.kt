package com.quickscreen.tv.media

internal interface PcmOutput {
    val playbackHead: Int
    val underruns: Int
    fun setSpeed(speed: Float): Boolean
    fun write(data: ByteArray, offset: Int, size: Int, blocking: Boolean): Int
    fun volume(mute: Boolean)
    fun flush()
    fun stop()
}

internal data class DirectAudioSnapshot(
    val positionMs: Long?,
    val queuedMs: Long?,
    val ageMs: Long?,
    val muted: Boolean,
    val signal: Boolean,
    val underruns: Int?,
    val writeErrors: Int,
    val fallback: Boolean,
    val pendingMs: Int = 0,
    val targetMs: Int = 40,
    val jitterMs: Double = 0.0,
    val speed: Float = 1f,
    val fixedRate: Boolean = false,
    val buffering: Boolean = false,
)

// Only the audio writer touches AudioTrack. The decoder reads a short-lived
// projection of the playback head, never the timestamp of the last arrival.
internal class DirectAudioClock {
    private data class Sample(val pts: Long, val queuedMs: Long, val sampledNs: Long, val speed: Float)
    private data class Packet(val start: Long, val pts: Long)
    private val packets = ArrayDeque<Packet>()
    @Volatile private var sample: Sample? = null
    @Volatile var queuedMs: Long? = null
        private set
    private var frames = 0L
    private var played = 0L
    private var lastWriteNs = 0L

    fun accepted(packetMs: Long, writtenBytes: Int, endOffset: Int, head: Int, nowNs: Long = System.nanoTime(), speed: Float = 1f) {
        // Stereo PCM16, 48 kHz. Android exposes an unsigned, wrapping 32-bit head.
        if (endOffset == writtenBytes) {
            if (packets.size >= 512) packets.removeFirst()
            packets.addLast(Packet(frames, packetMs))
        }
        frames += writtenBytes / 4
        val queued = (frames - head.toLong()) and 0xffff_ffffL
        if (queued > frames || queued > 48_000L) {
            queuedMs = null
            sample = null
            return
        }
        queuedMs = queued / 48
        lastWriteNs = nowNs
        if (frames - queued <= played) return // a stalled head must not refresh the audio clock
        played = frames - queued
        // A packet after a gap can be queued before the previous one is heard.
        while (packets.size > 1 && packets[1].start <= played) packets.removeFirst()
        val packet = packets.firstOrNull() ?: return
        val end = packets.getOrNull(1)?.start ?: frames
        sample = if (packet.start > played) null else
            Sample(packet.pts + (played - packet.start) / 48, (end - played) / 48, nowNs, speed)
    }

    fun positionMs(nowNs: Long = System.nanoTime()): Long? {
        val s = sample ?: return null
        val age = nowNs - s.sampledNs
        if (age !in 0L..150_000_000L) return null
        return s.pts + minOf(s.queuedMs, (age * s.speed / 1_000_000).toLong())
    }

    // Called on the writer only, before the next write. A track that has
    // drained during a pause must not trigger needless speed-up on resume.
    fun remainingMs(nowNs: Long = System.nanoTime()): Int {
        val s = sample ?: return 0
        val elapsedMs = (nowNs - lastWriteNs).coerceAtLeast(0) * s.speed / 1_000_000
        return ((queuedMs ?: 0L) - elapsedMs.toLong()).coerceAtLeast(0).toInt()
    }
}

// Retain the stream identity across a blocking JNI poll. A replaced stream can
// never feed its packet into a newer Direct or AirPlay output.
internal class DirectAudioStream(val session: String, private val output: PcmOutput, private val fallback: Boolean) {
    private val clock = DirectAudioClock()
    private val buffer = DirectAudioBuffer(output, { clock.remainingMs() }, ::write)
    @Volatile var closed = false
        private set
    @Volatile var muted = false
    @Volatile private var lastPacketNs: Long? = null
    @Volatile private var lastSignalNs: Long? = null
    @Volatile private var writeErrors = 0

    fun positionMs(): Long? = if (closed || muted) null else clock.positionMs()

    fun enqueue(data: ByteArray, ptsMs: Long, nowNs: Long = System.nanoTime()) {
        if (!closed) buffer.enqueue(data, ptsMs, nowNs)
    }

    fun close() {
        closed = true
        buffer.close()
    }

    fun snapshot(): DirectAudioSnapshot {
        val now = System.nanoTime()
        return DirectAudioSnapshot(
            positionMs(), clock.queuedMs, lastPacketNs?.let { (now - it).coerceAtLeast(0L) / 1_000_000L },
            muted, lastSignalNs?.let { now - it <= 500_000_000L } == true,
            runCatching { output.underruns }.getOrNull(), writeErrors, fallback,
            buffer.pendingMs, buffer.policy.targetMs, buffer.policy.jitterMs,
            buffer.speed, buffer.fixedRate, buffer.buffering && buffer.pendingMs > 0,
        )
    }

    fun write(data: ByteArray, ptsMs: Long) {
        if (closed) return
        if (data.isEmpty() || data.size % 4 != 0) {
            writeErrors++
            return
        }
        val now = System.nanoTime()
        lastPacketNs = now
        // A non-silent flag helps distinguish muted capture from a playback
        // failure. Do not retain any samples or expose audio contents.
        for (i in data.indices step 2) {
            val sample = (data[i + 1].toInt() shl 8) or (data[i].toInt() and 255)
            if (sample !in -32..32) {
                lastSignalNs = now
                break
            }
        }
        var offset = 0
        while (!closed && offset < data.size) {
            val count = try {
                output.write(data, offset, data.size - offset, true)
            } catch (_: IllegalStateException) {
                -1
            }
            if (closed) return
            if (count <= 0) {
                writeErrors++
                return
            }
            offset += count
            val head = runCatching { output.playbackHead }.getOrNull() ?: continue
            clock.accepted(ptsMs, count, offset, head, speed = buffer.speed)
        }
    }
}
