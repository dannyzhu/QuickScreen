package com.quickscreen.tv.airplay

internal fun resumedSpeed(rate: Float, playing: Boolean, current: Float): Float =
    if (!playing && rate == 1f) current else rate.coerceIn(0.25f, 3f)

internal data class VideoFrameSample(val fps: Double, val drops: Int)

// Use the producer's monotonic interval, never the independently scheduled HUD poll.
// Media3 replaces its counters when the renderer restarts.
internal class VideoFrameWindow(private var timeMs: Long, private var frames: Int) {
    private var decoder: Any? = null
    private var drops = 0
    fun sample(nowMs: Long, output: Int, dropped: Int, identity: Any?): VideoFrameSample {
        val elapsed = nowMs - timeMs
        val fps = if (elapsed > 0 && output >= frames) (output - frames) * 1000.0 / elapsed else 0.0
        val delta = if (decoder === identity && dropped >= drops) dropped - drops else dropped
        timeMs = nowMs
        frames = output
        decoder = identity
        drops = dropped
        return VideoFrameSample(fps, delta.coerceAtLeast(0))
    }
}
