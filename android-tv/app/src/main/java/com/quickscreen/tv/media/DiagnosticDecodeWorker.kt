package com.quickscreen.tv.media

import java.nio.ByteBuffer

private const val INPUT_COMPLETE = -3

/**
 * One decoder owner per receiver. A cancelled run can still be inside a slow MediaCodec call
 * when a new permission arrives. Serialize release and acquisition, and reject stale callbacks.
 * Only the two nonblocking native operations run under the lock, never MediaCodec.
 */
internal class DiagnosticDecodeWorker(
    private val poll: (ByteBuffer, LongArray) -> Int,
    private val report: (Long, Int, Long, Int) -> Unit,
    private val decoderFactory: ((Long, Int, Long, Int) -> Unit) -> DiagnosticDecoder = { DiagnosticDecoder(report = it) },
) : AutoCloseable {
    private val lock = Object()
    private var enabled = false
    private var closed = false
    private var generation = 0L
    private var thread: Thread? = null

    fun enable(allowed: Boolean) {
        synchronized(lock) {
            if (closed || enabled == allowed) return
            enabled = allowed
            generation++
            if (thread == null && allowed) {
                thread = Thread(::run, "qs-diagnostic-decode").apply {
                    isDaemon = true
                    start()
                }
            }
            lock.notifyAll()
        }
    }

    private fun run() {
        val frame = ByteBuffer.allocateDirect(1024 * 1024)
        val id = LongArray(1)
        while (true) {
            val epoch = synchronized(lock) {
                if (!enabled || closed) {
                    thread = null
                    return
                }
                generation
            }
            decoderFactory { run, frames, us, hardware ->
                synchronized(lock) {
                    if (epoch == generation) report(run, frames, us, hardware)
                }
            }.use { decoder ->
                while (true) {
                    frame.clear()
                    val size = synchronized(lock) {
                        if (epoch != generation) return@use
                        poll(frame, id)
                    }
                    if (size > 0) {
                        frame.position(0)
                        frame.limit(size)
                        decoder.frame(id[0], frame)
                    } else {
                        when (size) {
                            INPUT_COMPLETE -> decoder.finish(id[0])
                            0 -> decoder.tick()
                            else -> decoder.close()
                        }
                        synchronized(lock) {
                            if (epoch == generation) lock.wait(if (size == 0 || size == INPUT_COMPLETE) 4L else 50L)
                        }
                    }
                }
            }
        }
    }

    override fun close() {
        val worker = synchronized(lock) {
            closed = true
            enabled = false
            generation++
            lock.notifyAll()
            thread
        }
        if (worker != Thread.currentThread()) {
            try {
                worker?.join(1_500L)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }
}
