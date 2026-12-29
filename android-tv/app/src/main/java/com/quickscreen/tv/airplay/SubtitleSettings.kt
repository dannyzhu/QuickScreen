package com.quickscreen.tv.airplay

import java.util.Locale
import kotlin.math.roundToInt

internal data class SubtitleLanguage(val tag: String, val isDefault: Boolean = false)

private fun Locale.subtitleScript(): String = script.ifEmpty {
    if (language != "zh") "" else when (country) {
        "CN", "SG" -> "Hans"
        "TW", "HK", "MO" -> "Hant"
        else -> ""
    }
}

internal data class SubtitleSettings(
    val language: String = "off",
    val size: Int = 1,
    val background: Int = 1,
    val bottomDp: Int = DEFAULT_BOTTOM_DP,
) {
    // Only a language tag and style preferences are persisted, never a title, URI or track label.
    fun encode() = "$language|$size|$background|$bottomDp"

    fun bottomPixels(density: Float) = (bottomDp * density).roundToInt()

    fun stepBottom(direction: Int) = copy(bottomDp = if (direction == 0) DEFAULT_BOTTOM_DP
        else (bottomDp + direction).coerceIn(0, 100))

    companion object {
        const val DEFAULT_BOTTOM_DP = 3

        fun restore(value: String?): SubtitleSettings {
            val parts = value?.split('|') ?: return SubtitleSettings()
            if (parts.size !in 3..4 || !parts[0].matches(Regex("[a-zA-Z0-9-]{1,63}"))) return SubtitleSettings()
            val size = parts[1].toIntOrNull()?.takeIf { it in 0..2 } ?: return SubtitleSettings()
            val background = parts[2].toIntOrNull()?.takeIf { it in 0..2 } ?: return SubtitleSettings()
            val bottom = parts.getOrNull(3)?.toIntOrNull()?.takeIf { it in 0..100 } ?: DEFAULT_BOTTOM_DP
            return SubtitleSettings(parts[0], size, background, bottom)
        }
    }

    fun selectedIndex(tracks: List<SubtitleLanguage>, systemTag: String): Int? {
        if (language == "off" || tracks.isEmpty()) return null
        val wanted = Locale.forLanguageTag(if (language == "auto") systemTag else language)
        fun score(index: Int): Int {
            val other = Locale.forLanguageTag(tracks[index].tag)
            return when {
                wanted.language.isEmpty() || wanted.language != other.language -> 0
                wanted == other -> 3
                wanted.subtitleScript() == other.subtitleScript() -> 2
                wanted.subtitleScript().isEmpty() || other.subtitleScript().isEmpty() -> 1
                else -> 0
            }
        }
        tracks.indices.maxByOrNull(::score)?.takeIf { score(it) > 0 }?.let { return it }
        if (language != "auto") return null
        return tracks.indices.firstOrNull { tracks[it].isDefault } ?: 0
    }
}
