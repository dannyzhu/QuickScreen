@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.TrackGroup
import org.junit.Assert.*
import org.junit.Test

class PlaybackPolicyTest {
    private val tv = VideoLimits(3840, 2160)
    private val avc = VideoVariant(MimeTypes.VIDEO_H264, 1920, 1080, true, fps = 30f)
    private val vp = avc.copy(mime = MimeTypes.VIDEO_VP9)
    private val uhd = vp.copy(width = 3840, height = 2160)

    @Test fun hardwareOrderIsIndependentOfManifestOrder() {
        val all = listOf(avc, vp, vp.copy(mime = MimeTypes.VIDEO_H265), vp.copy(mime = MimeTypes.VIDEO_AV1))
        for (size in 1..4) {
            assertEquals(all[size - 1], tv.choose(all.take(size)).best)
            assertEquals(all[size - 1], tv.choose(all.take(size).reversed()).best)
        }
        assertEquals(avc, tv.choose(listOf(vp.copy(hardware = false), avc)).best)
        assertEquals(avc, tv.choose(listOf(vp.copy(supported = false), avc)).best)
        assertEquals(avc, tv.afterFailure(all.take(2), setOf(vp.mime!!)).best)
    }

    @Test fun compareAveragesBeforePeaksAndNeverCompareAverageWithPeak() {
        val x = avc.copy(average = 3000000, peak = 5100000)
        val y = vp.copy(average = 4100000, peak = 4400000)
        assertEquals(x, tv.choose(listOf(y, x)).best)
        assertEquals(y, tv.choose(listOf(y, x.copy(average = -1))).best)
        assertEquals(vp.mime, tv.choose(listOf(x.copy(peak = -1), vp.copy(peak = 6100000))).preferred)
        assertTrue(tv.choose(listOf(x, y)).summary.contains("1080p@30 均3.00M"))
        assertEquals(y, tv.choose(listOf(x.copy(average = 4700000), y)).best)
    }

    @Test fun noDowngradeOfResolutionCadenceOrHdrForLowerBitrates() {
        val low = avc.copy(average = 1)
        for (high in listOf(uhd, vp.copy(fps = 60f), vp.copy(hdr = true))) {
            val better = high.copy(average = 5)
            assertEquals(better, tv.choose(listOf(low, better)).best)
        }
    }

    @Test fun manualQualityStaysOnCodecAndHonorsCapsAndFailures() {
        val options = listOf(vp, avc, uhd, avc.copy(height = 720, supported = false))
        assertEquals(listOf(uhd, vp), qualityChoices(options, tv, false, vp.mime))
        assertEquals(listOf(uhd, avc), qualityChoices(options, tv, false, avc.mime))
        assertEquals(listOf(avc), qualityChoices(options, tv, true, vp.mime))
        assertEquals(listOf(vp), qualityChoices(options, VideoLimits(1920, 1080), false, null))
    }

    @Test fun manualUhdOverridePinsOnlyTheChosenIndex() {
        val group = TrackGroup("video", *listOf(vp, uhd).map {
            Format.Builder().setSampleMimeType(it.mime).setWidth(it.width).setHeight(it.height).build()
        }.toTypedArray())
        val override = VideoOption(uhd, group, 1).override()
        assertEquals(group, override.mediaTrackGroup)
        assertEquals(listOf(1), override.trackIndices)
        assertEquals(2160, group.getFormat(override.trackIndices.single()).height)
        assertEquals("正在切换至 2160p", manualQualityStatus(2160, 1080))
        assertEquals("手动 2160p", manualQualityStatus(2160, 2160))
    }

    @Test fun speedAndRemoteResume() {
        assertEquals(listOf("1×","1.25×","1.5×","1.75×","2×"), playbackSpeeds.map(::speedLabel))
        assertEquals(1.75f, resumedSpeed(1f, false, 1.75f))
        assertEquals(1f, resumedSpeed(1f, true, 2f))
        assertEquals(1.25f, resumedSpeed(1.25f, false, 1.75f))
    }

    @Test fun noReentrantFlushForTheEffectsQueue() {
        assertFalse(needsUhdEffects(false, false))
        assertFalse(needsUhdEffects(true, true))
        assertTrue(needsUhdEffects(true, false))
        assertFalse(allowKeyframeDrop(true, true))
        assertFalse(allowKeyframeDrop(false, false))
        assertTrue(allowKeyframeDrop(false, true))
        val cause = NoSuchElementException()
        assertFalse(isVideoQueueFailure(cause))
        cause.stackTrace = arrayOf(StackTraceElement("androidx.media3.exoplayer.video.VideoFrameRenderControl",
            "dropFrame", "VideoFrameRenderControl.java", 205))
        assertTrue(isVideoQueueFailure(IllegalStateException(cause)))
    }

    @Test fun producerTimingAndDecoderCounterReset() {
        val window = VideoFrameWindow(100, 60)
        val decoder = Any()
        assertEquals(VideoFrameSample(30.0, 1), window.sample(2100, 120, 1, decoder))
        assertEquals(VideoFrameSample(0.0, 0), window.sample(3100, 120, 1, decoder))
        assertEquals(VideoFrameSample(24.0, 4), window.sample(3600, 132, 5, decoder))
        assertEquals(VideoFrameSample(30.0, 2), window.sample(4600, 162, 2, Any()))
    }
}
