package com.quickscreen.tv.airplay

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HlsRecoveryTest {
    @Test fun pendingLocalPlaylistIsPolledBrieflyThenOnlyThatVariantIsSkipped() {
        fun pending(attempt: Int, alternatives: Boolean) = requireNotNull(hlsLoadPlan(
            localPlaylist = true, media = false, status = 503,
            errorCount = attempt, hasAlternative = alternatives,
        ))
        val first = pending(1, true)
        assertNull(first.excludeMs)
        assertTrue(first.retryMs!! in 80L..250L)
        val fallback = pending(2, true)
        assertTrue(fallback.excludeMs!! in 1_000L..5_000L)
        // An identical pending response for the only remaining track must not
        // blacklist it, or force an H.264 decoder downgrade.
        assertNull(pending(2, false).excludeMs)
        assertTrue(pending(2, false).retryMs!! in 100L..500L)
        assertEquals(HlsLoadPlan.STOP, pending(100, false).retryMs)
    }

    @Test fun failedVariantAndUnavailableVideoSegmentDoNotPoisonOtherTracks() {
        val pending = hlsLoadPlan(true, false, 503, 1, true, retryAfterSeconds = 1)!!
        assertEquals(1_000L, pending.retryMs)
        assertNotNull(pending.excludeMs)
        assertEquals(HlsLoadPlan.STOP, hlsLoadPlan(true, false, 404, 1, true)!!.retryMs)
        assertNotNull(hlsLoadPlan(true, false, 404, 1, true)!!.excludeMs)
        for (status in listOf(403, 404, 410, 500, 502, 503, 504)) {
            assertNotNull(hlsLoadPlan(false, true, status, 1, true)!!.excludeMs)
            assertNull(hlsLoadPlan(false, true, status, 1, false))
        }
        // External manifests, subtitle/audio and unknown failures stay with Media3.
        assertNull(hlsLoadPlan(false, false, 503, 1, true))
        assertNull(hlsLoadPlan(false, true, null, 1, true))
    }

    @Test fun exhaustedOrManualVariantGetsOneBoundedReselectionWhileKeepingOtherCodecsAndSubtitles() {
        val ids = listOf("0", "1", "2")
        assertEquals(setOf("0"), excludeFailedVariant(ids, "0", emptySet()))
        assertEquals(setOf("0", "1"), excludeFailedVariant(ids, "1", setOf("0")))
        assertNull(excludeFailedVariant(ids, "0", setOf("0")))
        assertNull(excludeFailedVariant(ids, "audio", emptySet()))
        assertNull(excludeFailedVariant(ids, "2", setOf("0", "1")))
        assertNull(excludeFailedVariant(listOf("0"), "0", emptySet()))
    }
}
