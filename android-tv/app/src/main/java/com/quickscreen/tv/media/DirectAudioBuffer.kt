package com.quickscreen.tv.media

import kotlin.math.abs
import kotlin.math.roundToInt

// Arrival times and sender PTS have independent epochs. Estimate variation
// from the difference between successive intervals, in milliseconds.
internal class DirectBufferPolicy {
    private var previousPts: Long? = null
    private var previousNs = 0L
    private var stableMs = 0.0
    private var catchingUp = false
    @Volatile var targetMs = 40
        private set
    @Volatile var jitterMs = 0.0
        private set

    fun arrival(ptsMs: Long, nowNs: Long) {
        val elapsed = (nowNs - previousNs) / 1_000_000.0
        val interval = previousPts?.let { ptsMs - it }
        previousNs = nowNs
        previousPts = ptsMs
        if (interval == null) return
        if (interval !in 0L..500L || elapsed !in 0.0..500.0) {
            jitterMs = 0.0
            targetMs = 40
            stableMs = 0.0
            catchingUp = false
            return
        }
        val error = abs(elapsed - interval)
        jitterMs += (error - jitterMs) / 16
        val required = 40 + maxOf(jitterMs * 4, error * 0.6).roundToInt().coerceAtMost(50)
        if (required >= targetMs) {
            targetMs = required
            stableMs = 0.0
        } else {
            stableMs += elapsed
            if (stableMs >= 200) {
                targetMs--
                stableMs = 0.0
            }
        }
    }

    fun underrun() {
        targetMs = (targetMs + 15).coerceAtMost(90)
        stableMs = 0.0
    }

    fun speed(bufferedMs: Int): Float {
        val excess = bufferedMs - targetMs
        catchingUp = if (catchingUp) excess > 10 else excess >= 30
        return when {
            !catchingUp -> 1f
            excess >= 160 -> 1.10f
            excess >= 80 -> 1.05f
            else -> 1.03f
        }
    }
}

// The JNI poller timestamps arrivals and never writes to a potentially
// blocking AudioTrack. A single writer per active session owns the PCM order.
internal class DirectAudioBuffer(
    private val output: PcmOutput,
    private val trackMs: () -> Int,
    private val play: (ByteArray, Long) -> Unit,
) {
    private data class Packet(val data: ByteArray, val pts: Long, val arrivedNs: Long)
    private val gate = Object()
    private val queue = ArrayDeque<Packet>()
    private var worker: Thread? = null
    private var underruns = 0
    @Volatile private var stopped = false
    @Volatile private var bytes = 0
    val pendingMs: Int get() = bytes / 192
    val policy = DirectBufferPolicy()
    @Volatile var buffering = true
        private set
    @Volatile var speed = 1f
        private set
    @Volatile var fixedRate = false
        private set

    fun enqueue(data: ByteArray, pts: Long, nowNs: Long) = synchronized(gate) {
        // Bound memory even for tiny or malformed packets. Back-pressure the
        // producer only at the hard limit instead of skipping speech.
        while (!stopped && (pendingMs >= 800 || queue.size >= 512)) gate.wait()
        if (stopped) return@synchronized
        policy.arrival(pts, nowNs)
        queue.addLast(Packet(data, pts, nowNs))
        bytes += data.size
        if (worker == null) {
            worker = Thread(::drain, "qs-audio-output").apply { isDaemon = true; start() }
        }
        gate.notifyAll()
    }

    fun close() = synchronized(gate) {
        stopped = true
        queue.clear()
        bytes = 0
        gate.notifyAll()
        worker?.interrupt()
        worker = null
    }

    private fun next(): Packet? {
        synchronized(gate) {
            while (!stopped) {
                val first = queue.firstOrNull()
                if (first == null) {
                    if (buffering) gate.wait() else {
                        gate.wait(90)
                        if (queue.isEmpty()) {
                            buffering = true
                            return null
                        }
                    }
                    continue
                }
                // Initial / post-underrun fill only. Never hold the last short
                // packet indefinitely if no additional samples arrive.
                if (buffering && pendingMs < policy.targetMs) {
                    val leftNs = policy.targetMs * 1_000_000L - (System.nanoTime() - first.arrivedNs)
                    if (leftNs > 0) {
                        gate.wait((leftNs + 999_999L) / 1_000_000L)
                        continue
                    }
                }
                buffering = false
                queue.removeFirst()
                bytes -= first.data.size
                gate.notifyAll()
                return first
            }
            return null
        }
    }

    private fun drain() {
        runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO) }
        underruns = runCatching { output.underruns }.getOrDefault(0)
        try {
            while (!stopped) {
                val packet = next()
                if (stopped) break
                val hardwareMs = if (packet == null) 0 else trackMs()
                val rate = synchronized(gate) { policy.speed(pendingMs + hardwareMs) }
                if (!fixedRate && rate != speed) {
                    if (output.setSpeed(rate)) speed = rate else {
                        output.setSpeed(1f)
                        fixedRate = true
                        speed = 1f
                    }
                }
                if (packet == null) continue
                play(packet.data, packet.pts)
                val count = runCatching { output.underruns }.getOrDefault(underruns)
                if (count > underruns) synchronized(gate) {
                    policy.underrun()
                    buffering = true
                }
                underruns = count
            }
        } catch (_: InterruptedException) {
            // close() wakes both the prebuffer wait and any blocked producer.
        }
    }
}
