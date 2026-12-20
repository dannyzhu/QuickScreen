package com.quickscreen.tv.airplay

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SubtitleTest {
    private val tracks = listOf(SubtitleLanguage("en", true), SubtitleLanguage("zh-TW"), SubtitleLanguage("zh-Hans"))

    @Test fun savedLanguageSurvivesTrackReorderingAndDoesNotForceAnUnrelatedLanguage() {
        val chosen = SubtitleSettings("zh-CN", size = 2, background = 0)
        assertEquals(chosen, SubtitleSettings.restore(chosen.encode()))
        assertEquals(0, chosen.selectedIndex(tracks.reversed(), "en"))
        assertNull(chosen.selectedIndex(tracks.take(2), "en"))
        assertEquals(2, chosen.selectedIndex(tracks, "fr"))
        assertEquals(SubtitleSettings(), SubtitleSettings.restore("bad|-1|8"))
        assertEquals(SubtitleSettings(), SubtitleSettings.restore(null))
    }

    @Test fun defaultIsOffAndAutoPrefersTheSystemScriptThenManifestDefault() {
        assertNull(SubtitleSettings().selectedIndex(tracks, "en"))
        val auto = SubtitleSettings("auto")
        assertEquals(2, auto.selectedIndex(tracks, "zh-CN"))
        assertEquals(1, auto.selectedIndex(tracks, "zh-Hant-HK"))
        assertEquals(0, auto.selectedIndex(tracks, "fr"))
        assertNull(auto.selectedIndex(emptyList(), "en"))
    }
}
