package com.quickscreen.tv.media

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Bounded correlation by the same PTS that MediaCodec returns on output.
 * All measurements stay on the TV's monotonic clock. */
internal class DisplayTiming {
    private data class Frame(
        val id: Long, val pts: Long, val arrival: Long, val keyframe: Boolean,
        var queued: Long = 0, var released: Long = 0, var rendered: Long = 0, var callback: Long = 0,
    )

    private val frames = linkedMapOf<Long, Frame>()
    private var latestOutput: Frame? = null
    private var latestKeyframe: Frame? = null
    private var latestRender: Frame? = null
    private var skipped = 0L
    private var callbacks = 0L

    @Synchronized fun reset() {
        frames.clear()
        latestOutput = null
        latestKeyframe = null
        latestRender = null
        skipped = 0
        callbacks = 0
    }

    @Synchronized fun arrive(id: Long, pts: Long, now: Long = System.nanoTime(), keyframe: Boolean = false) {
        if (frames.size >= 128) frames.remove(frames.keys.first())
        frames[pts] = Frame(id, pts, now, keyframe)
    }

    @Synchronized fun queue(pts: Long, now: Long = System.nanoTime()) {
        frames[pts]?.queued = now
    }

    @Synchronized fun release(pts: Long, now: Long = System.nanoTime()) {
        val f = frames[pts] ?: return
        if (f.queued < f.arrival || now < f.queued) return
        f.released = now
        latestOutput = f
        if (f.keyframe) latestKeyframe = f
    }

    @Synchronized fun skip(pts: Long) {
        frames.remove(pts)
        skipped++
    }

    @Synchronized fun rendered(pts: Long, nanoTime: Long, callback: Long = System.nanoTime()) {
        val f = frames.remove(pts) ?: return
        if (f.released == 0L || nanoTime < f.released) return
        f.rendered = nanoTime
        f.callback = callback
        callbacks++
        if (nanoTime > (latestRender?.rendered ?: 0)) latestRender = f
    }

    @Synchronized fun snapshot(stats: SurfaceDecoderStats, now: Long = System.nanoTime()): JsonObject {
        // A callback can be batched or missing on older Android devices.
        val f = latestRender?.takeIf { now - it.rendered in 0..500_000_000L } ?: latestOutput
        return buildJsonObject {
            if (stats.decoderName != null) put("hardware", stats.isHardware)
            put("input", stats.inputFrames)
            put("released", stats.renderedFrames)
            put("presentation_skips", skipped)
            put("rendered_callbacks", callbacks)
            put("dropped", stats.droppedFrames)
            put("pli", stats.pliRequests)
            put("decode_avg_us", (stats.avgDecodeMs * 1000).toLong())
            put("jitter_us", (stats.frameIntervalJitterMs * 1000).toLong())
            fun sample(name: String, frame: Frame?) {
                val sampleFrame = frame ?: return
                if (now - sampleFrame.arrival !in 0..3_000_000_000L) return
                put(name, buildJsonObject {
                    put("frame_id", sampleFrame.id)
                    put("pts_ms", sampleFrame.pts / 1000)
                    put("age_us", (now - sampleFrame.arrival) / 1000)
                    put("input_wait_us", (sampleFrame.queued - sampleFrame.arrival) / 1000)
                    put("decode_us", (sampleFrame.released - sampleFrame.queued) / 1000)
                    if (sampleFrame.rendered > 0 && sampleFrame.callback >= sampleFrame.rendered) {
                        put("callback_us", (sampleFrame.callback - sampleFrame.rendered) / 1000)
                    }
                    if (sampleFrame.rendered > 0) put("surface_us", (sampleFrame.rendered - sampleFrame.released) / 1000)
                })
            }
            sample("frame", f)
            sample("keyframe", latestKeyframe)
        }
    }
}
