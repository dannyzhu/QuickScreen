package com.quickscreen.tv.service

import com.quickscreen.tv.config.MirrorFrameRate
import com.quickscreen.tv.config.SystemConfig

internal data class MirrorOffer(val width: Int, val height: Int, val fps: Int)

internal fun fitPanel(width: Int, height: Int, long: Int, short: Int): Pair<Int, Int> {
    val scale = minOf(1.0, long.toDouble() / maxOf(width, height), short.toDouble() / minOf(width, height))
    return ((width * scale).toInt() and -2) to ((height * scale).toInt() and -2)
}

// The sender can still select AVC when HEVC is advertised. Check the actual
// decoder size pair, including rotation, rather than independent maximum axes.
internal fun mirrorOffer(
    system: SystemConfig,
    output: Triple<Int, Int, Int>,
    decoderFps: (Int, Int) -> Int,
): MirrorOffer {
    val (width, height, hz) = output
    val limit = system.airPlayResolution
    val fallback = MirrorOffer(1920, 1080, 30)
    if (minOf(width, height) < 240) return fallback
    for ((long, short) in listOf(5120 to 2880, 3840 to 2160, 2560 to 1440, 1920 to 1080)) {
        if (long > limit.longEdge) continue
        val (w, h) = fitPanel(width, height, long, short)
        if (minOf(w, h) < 240) continue
        // Mirror negotiation offers 30 or 60 fps. Avoid rounding a 24/50 fps decoder up.
        val decoderLimit = decoderFps(w, h)
        if (decoderLimit < 30) continue
        val prefer30 = system.airPlayFps == MirrorFrameRate.FPS30 ||
            (system.airPlayFps == MirrorFrameRate.AUTO && (maxOf(w, h) > 3840 || minOf(w, h) > 2160))
        return MirrorOffer(w, h, if (prefer30 || hz < 50 || decoderLimit < 60) 30 else 60)
    }
    return fallback
}
