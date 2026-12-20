package com.quickscreen.tv.airplay

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BraviaOutputTest {
    @Test fun onlyTheAffectedUhdPanelNeedsAnRgbPresentationPass() {
        fun enabled(model: String = "BRAVIA 4K AE2", width: Int = 3840, ui: Int = 1920,
                    fallback: Boolean = false, software: Boolean = false, sdk: Int = 34) =
            useUhdVideoSurface(model, sdk, width, 2160, ui, 1080, fallback, software)
        assertTrue(enabled())
        assertFalse(enabled(width = 1920))
        assertFalse(enabled(ui = 3840))
        assertFalse(enabled(model = "AFTMM"))
        assertFalse(enabled(sdk = 25))
        assertFalse(enabled(fallback = true))
        assertFalse(enabled(software = true))
    }
}
