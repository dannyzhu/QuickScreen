package com.quickscreen.tv.ui

import org.junit.Assert.*
import org.junit.Test

class WallpaperGlTest {
    @Test fun emptyImmersiveGalleryUsesLocalPhotosWithoutMixingThemIntoUploads() {
        val config = com.quickscreen.tv.config.QuickScreenConfig()
        val assets = java.io.File("../..", "macos/Sources/QuickScreenSystem/StandbyAssets")
        val cache = java.nio.file.Files.createTempDirectory("qs-wallpapers").toFile()
        try {
            val stock = prepareStandbyPhotos(cache) { assets.resolve(it).inputStream() }
            assertEquals(listOf("alpine.jpg", "coast.jpg", "dunes.jpg"), stock.map { it.file })
            assertTrue(stock.all { resolveWallpaperSlideSpec(it.file, cache).localFile != null })
            assertTrue(useGlWallpaper("immersive", true, stock.map { it.file }, 0x30000))
            val legacy = com.quickscreen.tv.config.WallpaperItem("default", "builtin://aurora-grid")
            val custom = com.quickscreen.tv.config.WallpaperItem("mine", "media/custom.jpg")
            assertEquals(stock, standbySlides(config.display.layout, emptyList(), stock))
            assertEquals(stock, standbySlides("immersive", listOf(legacy), stock))
            assertEquals(listOf(custom), standbySlides("immersive", listOf(legacy, custom), stock))
            assertTrue(standbySlides("split", emptyList(), stock).isEmpty())
            assertTrue(standbySlides("guide", emptyList(), stock).isEmpty())
        } finally { cache.deleteRecursively() }
    }

    @Test fun hdrRequiresCapableDisplayPlanAndGainButNotUhdOrMotion() {
        fun eligible(enabled: Boolean = true, gain: Boolean = true, sdk: Int = 34, low: Boolean = false,
                     gles: Int = 0x30000, layout: String = "immersive", width: Int = 1920) =
            hdrWallpaperEligible(enabled, layout, gain, low, sdk, gles, width, width * 9 / 16)
        assertTrue(eligible())
        assertTrue(eligible(width = 3840))
        assertFalse(eligible(enabled = false))
        assertFalse(eligible(gain = false))
        assertFalse(eligible(sdk = 25))
        assertFalse(eligible(low = true))
        assertFalse(eligible(gles = 0x20000))
        assertFalse(eligible(layout = "classic"))
        assertFalse(eligible(width = 1280))
    }

    @Test fun staticHdrWallpaperDoesNotMove() {
        val initial = wallpaperUv(1440, 1920, "cover", 0f, false, false)
        assertEquals(initial, wallpaperUv(1440, 1920, "cover", 1f, false, false))
    }

    @Test fun hdrInputDoesNotImplyHdrOutput() {
        val tv = QuickScreenUiState(wallpaperSource = "HEIC HDR", decodedWallpaper = 1440 to 1080)
        assertTrue(formatDisplayDiagnostics(tv, 1920, 1080, 2f).contains("HEIC HDR → JPEG sRGB · SDR"))
        val hdr = tv.copy(wallpaperHdrOutput = "HDR scRGB FP16")
        assertTrue(formatDisplayDiagnostics(hdr, 1920, 1080, 2f).contains("GL 1920×1080"))
        assertTrue(formatDisplayDiagnostics(hdr, 1920, 1080, 2f).contains("HDR scRGB FP16"))
    }

    @Test fun onlyAnimatedLocalImmersiveSlidesUseGl() {
        val slides = listOf("media/a.jpg")
        assertTrue(useGlWallpaper("immersive", true, slides, 0x20000))
        assertFalse(useGlWallpaper("immersive", false, slides, 0x30000))
        assertFalse(useGlWallpaper("immersive", true, slides, 0x10000))
        assertFalse(useGlWallpaper("immersive", true, slides + "builtin://abc", 0x30000))
        assertFalse(useGlWallpaper("immersive", true, emptyList(), 0x30000))
        assertFalse(useGlWallpaper("classic", true, slides, 0x30000))
    }

    @Test fun oscillationAndUvPreserveAspectAndCoverage() {
        assertEquals(0f, wallpaperPhase(0))
        assertEquals(1f, wallpaperPhase(18000))
        assertEquals(0.5f, wallpaperPhase(27000))
        assertEquals(0f, wallpaperPhase(36000))
        for ((w,h) in listOf(1080 to 1920, 3840 to 2160, 3840 to 960)) {
            for (i in 0..100) {
                val frame = wallpaperUv(w, h, "cover", i / 100f, i % 2 == 0)
                assertTrue(frame.dx >= -0.0001 && frame.dx + frame.sx <= 1.0001)
                assertTrue(frame.dy >= -0.0001 && frame.dy + frame.sy <= 1.0001)
                assertEquals(3840f/2160f, frame.sx * w / (frame.sy * h), 0.001f)
            }
        }
        assertTrue(wallpaperUv(1080, 1920, "contain", 0f, false).sx > 1f)
    }
}
