package com.quickscreen.tv.airplay

import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import org.junit.Assert.*
import org.junit.Test

class HdrOutputTest {
    @Test fun useTransferNotBitDepthOrPrimaries() {
        assertTrue(needsNativeHdr(C.COLOR_TRANSFER_ST2084, null, null))
        assertTrue(needsNativeHdr(C.COLOR_TRANSFER_HLG, null, null))
        assertTrue(needsNativeHdr(null, MimeTypes.VIDEO_DOLBY_VISION, null))
        assertFalse(needsNativeHdr(null, null, "vp09.02.51.10"))
        assertTrue(needsNativeHdr(null, null, "vp09.02.51.10.01.09.16.09.00,mp4a.40.2"))
        assertTrue(needsNativeHdr(null, null, "av01.0.12M.10.0.110.09.18.09.0"))
        assertFalse(needsNativeHdr(C.COLOR_TRANSFER_SDR, null, "vp09.02.51.10.01.09.16.09.00"))
        assertFalse(needsNativeHdr(null, null, "vp09.02.51.10.01.09.01.09.00"))
    }

    @Test fun trackIdsFollowTheMasterIncludingTrickPlay() {
        assertEquals(setOf("2", "3"), hdrVariantIds(listOf(
            "#EXT-X-STREAM-INF:BANDWIDTH=1,VIDEO-RANGE=SDR",
            "#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=1",
            "#EXT-X-MEDIA:TYPE=AUDIO",
            "#EXT-X-STREAM-INF:BANDWIDTH=2,VIDEO-RANGE=PQ",
            "#EXT-X-STREAM-INF:VIDEO-RANGE=HLG,BANDWIDTH=3",
        )))
    }
}
