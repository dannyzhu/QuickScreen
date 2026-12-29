package com.quickscreen.tv.service

import com.quickscreen.tv.config.*
import org.junit.Assert.assertEquals
import org.junit.Test

class MirrorOfferTest {
    @Test fun fiveKPanelDoesNotReportAFourKLabel() {
        val ui = com.quickscreen.tv.ui.QuickScreenUiState(displayWidth = 5120, displayHeight = 2880)
        assertEquals("5K 5120×2880@60Hz", ui.formattedDisplayResolution)
    }

    @Test fun requestsPhysicalPixelsWithinHardwareAndFpsLimits() {
        val screen = Triple(5120, 2880, 60)
        val cfg = SystemConfig()
        val five = cfg.copy(airPlayResolution = MirrorResolution.FIVE_K)
        assertEquals(MirrorOffer(3840,2160,60), mirrorOffer(cfg,screen) { _,_ -> 60 })
        assertEquals(MirrorOffer(5120,2880,30), mirrorOffer(five,screen) { _,_ -> 60 })
        assertEquals(MirrorOffer(5120,2880,60), mirrorOffer(five.copy(airPlayFps=MirrorFrameRate.FPS60),screen) { _,_ -> 60 })
        assertEquals(MirrorOffer(3840,2160,30), mirrorOffer(five,screen) { w,_ -> if(w>3840) 0 else 30 })
        assertEquals(MirrorOffer(1920,1080,60), mirrorOffer(cfg,screen) { w,_ -> if(w>1920) 0 else 60 })
        assertEquals(MirrorOffer(1080,3840,30), mirrorOffer(cfg,Triple(1440,5120,30)) { _,_ -> 60 })
    }

    @Test fun neverRoundsUpTheDecoderBudget() {
        val panel = Triple(3840, 2160, 60)
        val cfg = SystemConfig()
        assertEquals(MirrorOffer(3840, 2160, 30), mirrorOffer(cfg, panel) { _, _ -> 50 })
        assertEquals(MirrorOffer(2560, 1440, 60), mirrorOffer(cfg, panel) { w, _ -> if (w > 2560) 24 else 60 })
    }

    @Test fun directChecksActualSizeInsteadOfExtrapolatingFrom4k() {
        val cap = HardwareVideoCodecCap("h265",8192,4320,60,60)
        assertEquals(Triple(3840,1080,60), resolveSingleCodecCapability(5120,1440,60,cap))
        assertEquals(Triple(5120,1440,30), resolvePerCodecCapabilities(5120,1440,60,
            listOf(cap.copy(maxFpsAtDisplay=30)))["h265"])
    }
}
