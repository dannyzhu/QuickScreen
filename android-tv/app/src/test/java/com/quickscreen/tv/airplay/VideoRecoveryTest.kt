package com.quickscreen.tv.airplay

import androidx.media3.common.MimeTypes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class VideoRecoveryTest {
    private val vp9 = VideoVariant(MimeTypes.VIDEO_VP9, 3840, 2160, true)
    private val avc = VideoVariant(MimeTypes.VIDEO_H264, 1920, 1080, true)
    private val hevc = vp9.copy(mime = MimeTypes.VIDEO_H265)
    private val uhd = VideoLimits(3840, 2160)

    @Test fun onlyRecognizedMtkClearVp9CodecPrivateIsRemoved() {
        val name = "OMX.MTK.VIDEO.DECODER.VP9"
        val data = androidx.media3.common.util.CodecSpecificDataUtil
            .buildVp9CodecPrivateInitializationData(0, 40, 8, 1).single()
        assertTrue(isMtkVp9PrivateData(name, false, listOf(data)))
        assertTrue(isMtkVp9PrivateData("c2.mtk.vp9.decoder", false, listOf(data)))
        assertFalse(isMtkVp9PrivateData(name, true, listOf(data)))
        for (other in listOf("$name.secure", "OMX.MTK.VIDEO.DECODER.AVC", "c2.qti.vp9.decoder", "OMX.google.vp9.decoder")) {
            assertFalse(isMtkVp9PrivateData(other, false, listOf(data)))
        }
        for (other in listOf(emptyList(), listOf(data, data), listOf(data.copyOf(11)), listOf(ByteArray(12)))) {
            assertFalse(isMtkVp9PrivateData(name, false, other))
        }
    }

    @Test fun brokenCodecIsSkippedWithoutLoweringOtherFamiliesOrTheNextSession() {
        val tracks = listOf(vp9, avc, hevc)
        val fallback = uhd.afterFailure(tracks, setOf(MimeTypes.VIDEO_VP9))
        assertEquals(hevc.mime, fallback.preferred)
        assertTrue(fallback.summary.contains("VP9 2160p→无"))
        assertEquals(avc.mime, VideoLimits(1920, 1080).afterFailure(tracks, setOf(MimeTypes.VIDEO_VP9)).preferred)
        assertEquals(vp9.mime, uhd.choose(listOf(vp9, avc)).preferred)
    }

    @Test fun neverRetryOnlyFailedOrUnsupportedAlternatives() {
        val tracks = listOf(vp9, avc.copy(supported = false), hevc)
        assertNull(uhd.afterFailure(tracks, setOf(MimeTypes.VIDEO_VP9, MimeTypes.VIDEO_H265)).preferred)
    }

    @Test fun vp9LevelMayChangeButProfileDepthAndChromaMustMatch() {
        val base = byteArrayOf(1, 1, 0, 2, 1, 40, 3, 1, 8, 4, 1, 1)
        assertTrue(sameVp9Layout(base, base.copyOf().apply { this[5] = 50 }))
        for (index in listOf(2, 8, 11)) {
            assertFalse(sameVp9Layout(base, base.copyOf().apply { this[index]++ }))
        }
        assertFalse(sameVp9Layout(base, null))
        assertFalse(sameVp9Layout(base, ByteArray(4)))
    }

    @Test fun audioAndNetworkRetryOnceWithoutChangingVideo() {
        for (used in listOf(false, true)) {
            assertEquals(if (used) PlaybackRecovery.STOP else PlaybackRecovery.RETRY_AUDIO,
                recoveryFor("audio/mp4a-latm", true, false, used, emptySet(), true))
            assertEquals(if (used) PlaybackRecovery.STOP else PlaybackRecovery.RETRY_NETWORK,
                recoveryFor(null, false, true, used, emptySet(), true))
        }
    }

    @Test fun neverReenterFailedDecoderOrLoopWhenNoAlternativeIsLeft() {
        val mime = MimeTypes.VIDEO_VP9
        assertEquals(PlaybackRecovery.SWITCH_VIDEO, recoveryFor(mime, true, false, false, emptySet(), true))
        assertEquals(PlaybackRecovery.STOP, recoveryFor(mime, true, false, false, emptySet(), false))
        assertEquals(PlaybackRecovery.STOP, recoveryFor(mime, true, false, false, setOf(mime), true))
        assertEquals(PlaybackRecovery.STOP, recoveryFor(avc.mime, true, false, false, setOf(mime), false))
        assertEquals("VP9 解码失败", failedDecoderSummary(setOf(mime)))
    }
}
