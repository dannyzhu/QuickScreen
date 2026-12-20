package com.quickscreen.tv.airplay

import androidx.media3.common.MimeTypes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class VideoLadderTest {
    private val hd = VideoVariant(MimeTypes.VIDEO_H264, 1920, 1080, true)
    private val avc = hd.copy(width = 3840, height = 2160)
    private val hevc = avc.copy(mime = MimeTypes.VIDEO_H265)
    private val vp9 = avc.copy(mime = MimeTypes.VIDEO_VP9)
    private val av1 = avc.copy(mime = MimeTypes.VIDEO_AV1)
    private val tv = VideoLimits(3840, 2160)

    @Test fun preferHevcAtEqualResolutionButNeverOverAHigherPlayableTrack() {
        assertEquals(MimeTypes.VIDEO_H265, tv.choose(listOf(hd, avc, hevc)).preferred)
        assertEquals(MimeTypes.VIDEO_H264, tv.choose(listOf(hd, hevc.copy(supported = false), avc)).preferred)
        for (higher in listOf(vp9, av1)) {
            val choice = tv.choose(listOf(hd, hd.copy(mime = MimeTypes.VIDEO_H265), higher))
            assertEquals(higher.mime, choice.preferred)
        }
    }

    @Test fun debugDistinguishesMissingProfilesFromUnsupportedAndDisplayLimitedOnes() {
        val tracks = listOf(hd, hevc.copy(supported = false), av1.copy(width = 7680, height = 4320))
        val choice = tv.choose(tracks)
        assertEquals("H.264 1080p · H.265 2160p→无 · AV1 4320p→无", choice.summary)
        assertEquals("H.264 1080p", tv.choose(listOf(hd)).summary)
        val small = VideoLimits(1920, 1080).choose(listOf(hd, avc))
        assertEquals("H.264 2160p→1080p", small.summary)
        assertTrue(tv.choose(emptyList()).summary.isEmpty())
    }

    @Test fun rollbackDoesNotReenableHigherProfilesAndUnknownSizesAreNotInvented() {
        assertEquals(VideoLimits(3840, 2160), videoLimits(7680, 4320, false, false))
        assertEquals(VideoLimits(1920, 1080), videoLimits(3840, 2160, true, false))
        assertEquals(VideoLimits(1280, 720), videoLimits(3840, 2160, true, true))
        val limited = videoLimits(3840, 2160, true, false).choose(listOf(hd, hevc))
        assertEquals(MimeTypes.VIDEO_H264, limited.preferred)
        val unknown = tv.choose(listOf(hd.copy(width = -1, height = -1)))
        assertEquals(null, unknown.preferred)
        assertEquals("H.264 未知", unknown.summary)
    }
}
