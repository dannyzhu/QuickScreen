package com.quickscreen.tv.ui

import org.junit.Assert.assertEquals
import org.junit.Test

class StandbyDisplayTest {
    @Test
    fun standbyAdaptsToOutputWindowApiAndMemoryWithoutModelChecks() {
        fun plan(w: Int = 1920, h: Int = 1080, output: Int = 3840, height: Int = 2160,
                 lowRam: Boolean = false, sdk: Int = 34, heap: Int = 192, enabled: Boolean = true) =
            standbyPlan(w, h, output, height, enabled, lowRam, heap, sdk)
        val hd = StandbyPlan(false, StandbyRenderer.WINDOW)
        val native = StandbyPlan(true, StandbyRenderer.WINDOW)
        assertEquals(StandbyPlan(true, StandbyRenderer.EMBEDDED), plan())
        assertEquals(StandbyPlan(true, StandbyRenderer.DIRECT), plan(sdk = 25))
        assertEquals(StandbyPlan(true, StandbyRenderer.DIRECT), plan(sdk = 33))
        assertEquals(native, plan(3840, 2160))
        assertEquals(hd, plan(output = 1920, height = 1080))
        assertEquals(native, plan(1600, 900))
        assertEquals(native, plan(1920, 1000))
        assertEquals(native, plan(1080, 1920))
        assertEquals(hd, plan(lowRam = true))
        assertEquals(hd, plan(sdk = 25, heap = 128))
        for (sdk in listOf(25, 34)) {
            assertEquals(hd, plan(sdk = sdk, enabled = false))
            assertEquals(hd, plan(3840, 2160, sdk = sdk, enabled = false))
        }
    }

    @Test
    fun unavailableDirectSurfaceRetainsThePreviousCompatibilityPathWithoutRetryLoops() {
        val fallback = standbyFallback(StandbyRenderer.DIRECT)
        assertEquals(StandbyRenderer.PRESENTATION, fallback)
        assertEquals(StandbyRenderer.WINDOW, standbyFallback(fallback))
        assertEquals(StandbyRenderer.WINDOW, standbyFallback(StandbyRenderer.EMBEDDED))
        assertEquals(StandbyRenderer.WINDOW, standbyFallback(StandbyRenderer.WINDOW))
    }

    @Test
    fun fixingFirstSlideImmediatelySelectsItEvenAfterRotationOrReordering() {
        assertEquals(0, wallpaperIndex(2, 4, 0))
        assertEquals(2, wallpaperIndex(2, 4, 15))
        assertEquals(1, wallpaperIndex(2, 2, 15))
        assertEquals(-1, wallpaperIndex(2, 0, 0))
        assertEquals(-1, wallpaperIndex(0, 0, 15))
    }

    @Test
    fun diagnosticsDistinguishSubmittedStandbyFramesFromSystemUiAndOutputMode() {
        val tv = QuickScreenUiState(displayWidth = 3840, displayHeight = 2160)
        assertEquals(
            "4K 3840×2160@60Hz\n壁纸 GL 3840×2160 · 文字 1920×1080\n壁纸解码 3840×2160",
            formatDisplayDiagnostics(tv.copy(glWallpaper = true, decodedWallpaper = 3840 to 2160), 1920, 1080, 2f),
        )
        assertEquals(
            "4K 3840×2160@60Hz\n待机渲染 3840×2160 · 系统窗口 1920×1080\n壁纸解码 1620×1080",
            formatDisplayDiagnostics(tv.copy(uhdStandby = true, decodedWallpaper = 1620 to 1080), 1920, 1080, 2f),
        )
        assertEquals(
            "4K 3840×2160@60Hz\n待机渲染 3840×2160 · 系统窗口 1920×1080",
            formatDisplayDiagnostics(tv.copy(uhdStandby = true), 1920, 1080, 2f),
        )
        assertEquals(
            "4K 3840×2160@60Hz (UI 1920x1080 · 2.0x)",
            formatDisplayDiagnostics(tv, 1920, 1080, 2f),
        )
    }
}
