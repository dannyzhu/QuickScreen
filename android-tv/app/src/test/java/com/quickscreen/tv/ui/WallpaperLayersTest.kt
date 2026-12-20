package com.quickscreen.tv.ui

import androidx.compose.runtime.AbstractApplier
import androidx.compose.runtime.Composition
import androidx.compose.runtime.Recomposer
import androidx.compose.runtime.remember
import java.io.File
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

class WallpaperLayersTest {
    @Test
    fun bothSlidesKeepTheirOwnMotionAndPainterAcrossPromotionAndFadeEnd() {
        val a = WallpaperSlideSpec("a", "a", File("a"))
        val b = WallpaperSlideSpec("b", "b", File("b"))
        val recomposer = Recomposer(Dispatchers.Unconfined)
        val composition = Composition(object : AbstractApplier<Unit>(Unit) {
            override fun insertTopDown(index: Int, instance: Unit) = Unit
            override fun insertBottomUp(index: Int, instance: Unit) = Unit
            override fun remove(index: Int, count: Int) = Unit
            override fun move(from: Int, to: Int, count: Int) = Unit
            override fun onClear() = Unit
        }, recomposer)
        // Use real Compose identity, without a device clock or Coil. A new token means
        // the layer lost all remembered state, including its running animation.
        val tokens = mutableMapOf<String, Any>()
        fun render(state: WallpaperCrossfadeState) {
            composition.setContent {
                WallpaperLayers(state) { slide ->
                    tokens[slide.slideKey] = remember { Any() }
                }
            }
        }
        try {
            val initial = WallpaperCrossfadeState(a)
            render(initial)
            val current = tokens.getValue("a")
            val pending = reduceWallpaperTargetChanged(initial, b).first
            render(pending)
            val decoded = tokens.getValue("b")
            val fading = reduceWallpaperDecodeFinished(pending, "b").first
            render(fading)
            assertSame(current, tokens.getValue("a"))
            assertSame(decoded, tokens.getValue("b"))
            render(reduceWallpaperFadeFinished(fading, fading.fadeGen))
            assertSame(decoded, tokens.getValue("b"))
        } finally {
            composition.dispose()
            recomposer.cancel()
        }
    }

    @Test
    fun failedDecodeKeepsCurrentImageAndAllowsNextRotationEvenWithLateCallbacks() {
        val a = WallpaperSlideSpec("a", "a", File("a"))
        val b = WallpaperSlideSpec("b", "b", File("b"))
        val c = WallpaperSlideSpec("c", "c", File("c"))
        val initial = WallpaperCrossfadeState(a)
        val loading = reduceWallpaperTargetChanged(initial, b).first
        val failed = reduceWallpaperDecodeFinished(loading, "b", success = false).first
        assertEquals(initial, failed)
        val retry = reduceWallpaperTargetChanged(failed, c).first
        assertEquals(retry, reduceWallpaperDecodeFinished(retry, "b", success = true).first)
        assertEquals(retry, reduceWallpaperDecodeFinished(retry, "b", success = false).first)
        val fading = reduceWallpaperDecodeFinished(retry, "c", success = true).first
        assertEquals(a, fading.outgoing)
        assertEquals(c, fading.active)
    }
}
