package com.quickscreen.tv.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TvDisplayModeSelectorTest {

    @Test
    fun selects4k60OnFireTvStick4kModeTable() {
        val modes = listOf(
            DisplayModeCandidate(modeId = 1, width = 1920, height = 1080, refreshRate = 60f),
            DisplayModeCandidate(modeId = 2, width = 1920, height = 1080, refreshRate = 59.94f),
            DisplayModeCandidate(modeId = 3, width = 3840, height = 2160, refreshRate = 59.94f),
            DisplayModeCandidate(modeId = 4, width = 1280, height = 720, refreshRate = 59.94f),
            DisplayModeCandidate(modeId = 5, width = 3840, height = 2160, refreshRate = 50f),
            DisplayModeCandidate(modeId = 6, width = 3840, height = 2160, refreshRate = 60.000004f),
            DisplayModeCandidate(modeId = 7, width = 3840, height = 2160, refreshRate = 30f),
        )

        val selected = selectBestHdmiDisplayMode(modes)
        assertEquals(6, selected?.modeId)
        assertEquals(3840, selected?.width)
        assertEquals(2160, selected?.height)
        assertEquals(60.000004f, selected?.refreshRate ?: 0f, 0.000001f)
        assertEquals(3840L * 2160L, selected?.pixelCount)
    }

    @Test
    fun prefers1080p60Over4k30OnHdmi14Table() {
        val modes = listOf(
            DisplayModeCandidate(modeId = 1, width = 1920, height = 1080, refreshRate = 60f),
            DisplayModeCandidate(modeId = 2, width = 3840, height = 2160, refreshRate = 30f),
        )

        val selected = selectBestHdmiDisplayMode(modes)
        assertEquals(1, selected?.modeId)
        assertEquals(1920, selected?.width)
        assertEquals(1080, selected?.height)
        assertEquals(60f, selected?.refreshRate ?: 0f, 0.0001f)
    }

    @Test
    fun fallsBackToHighestResolutionAndRefreshRateWhenAllModesBelow50Hz() {
        val modes = listOf(
            DisplayModeCandidate(modeId = 1, width = 1920, height = 1080, refreshRate = 30f),
            DisplayModeCandidate(modeId = 2, width = 3840, height = 2160, refreshRate = 24f),
            DisplayModeCandidate(modeId = 3, width = 3840, height = 2160, refreshRate = 30f),
        )

        val selected = selectBestHdmiDisplayMode(modes)
        assertEquals(3, selected?.modeId)
        assertEquals(3840, selected?.width)
        assertEquals(2160, selected?.height)
        assertEquals(30f, selected?.refreshRate ?: 0f, 0.0001f)
    }

    @Test
    fun returnsNullForEmptyOrInvalidModeList() {
        assertNull(selectBestHdmiDisplayMode(emptyList()))
        assertNull(
            selectBestHdmiDisplayMode(
                listOf(
                    DisplayModeCandidate(modeId = 1, width = 0, height = 1080, refreshRate = 60f),
                    DisplayModeCandidate(modeId = 2, width = 1920, height = -1, refreshRate = 60f),
                ),
            ),
        )
    }
}
