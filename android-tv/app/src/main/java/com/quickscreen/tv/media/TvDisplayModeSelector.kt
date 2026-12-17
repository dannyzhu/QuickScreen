package com.quickscreen.tv.media

data class DisplayModeCandidate(
    val modeId: Int,
    val width: Int,
    val height: Int,
    val refreshRate: Float,
) {
    val pixelCount: Long
        get() = width.toLong() * height.toLong()
}

fun selectBestHdmiDisplayMode(modes: List<DisplayModeCandidate>): DisplayModeCandidate? {
    val valid = modes.filter { it.width > 0 && it.height > 0 }
    if (valid.isEmpty()) return null

    val pool = valid.filter { it.refreshRate >= 50f }.ifEmpty { valid }
    return pool.maxWithOrNull(
        compareBy<DisplayModeCandidate> { it.pixelCount }.thenBy { it.refreshRate },
    )
}
