package com.quickscreen.tv.airplay

import java.util.Locale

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
) {
    // Only a language tag and style indices are persisted, never a title, URI or track label.
    fun encode() = "$language|$size|$background"

    companion object {
        fun restore(value: String?): SubtitleSettings {
            val parts = value?.split('|') ?: return SubtitleSettings()
            if (parts.size != 3 || !parts[0].matches(Regex("[a-zA-Z0-9-]{1,63}"))) return SubtitleSettings()
            val size = parts[1].toIntOrNull()?.takeIf { it in 0..2 } ?: return SubtitleSettings()
            val background = parts[2].toIntOrNull()?.takeIf { it in 0..2 } ?: return SubtitleSettings()
            return SubtitleSettings(parts[0], size, background)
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
