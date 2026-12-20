package com.quickscreen.tv.airplay

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AdaptiveVideoTest {
    @Test fun onlyAdaptiveFireTvHardwareWithMultipleResolutionsMayUseTheLargerConfiguration() {
        fun enabled(model: String = "AFTMM", name: String = "OMX.MTK.VIDEO.DECODER.AVC",
                    adaptive: Boolean = true, multipleSizes: Boolean = true, fallback: Boolean = false) =
            useAdaptiveMtkSurface(model, name, adaptive, multipleSizes, fallback)
        assertTrue(enabled())
        assertTrue(enabled(name = "OMX.MTK.VIDEO.DECODER.HEVC"))
        assertFalse(enabled(adaptive = false))
        assertFalse(enabled(multipleSizes = false))
        assertFalse(enabled(fallback = true))
        assertFalse(enabled(model = "unknown"))
        assertFalse(enabled(name = "OMX.MTK.VIDEO.DECODER.AVC.secure"))
        assertFalse(enabled(name = "c2.mtk.avc.decoder"))
    }
}
