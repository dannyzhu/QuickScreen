@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import androidx.media3.common.C
import org.junit.Assert.*
import org.junit.Test

class PlaybackStartupTest {
    @Test fun startupKeepsFirstMeasurementsAndSeparatesParallelStages() {
        val timing = PlaybackStartup(1000L)
        assertTrue(timing.summary().contains("首帧回调 —"))
        timing.loaded(C.DATA_TYPE_MANIFEST, C.TRACK_TYPE_UNKNOWN, 23, mapOf(
            "x-quickscreen-fcup-ms" to listOf("617"), "Location" to listOf("private"),
        ), localMaster = true)
        timing.loaded(C.DATA_TYPE_MANIFEST, C.TRACK_TYPE_UNKNOWN, 52)
        timing.loaded(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_AUDIO, 31)
        timing.loaded(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_TEXT, 33)
        timing.loaded(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_VIDEO, 242)
        timing.decoderInitialized(12)
        timing.firstInput(1280)
        timing.firstOutput(1303)
        timing.rendered(1352)
        timing.loaded(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_VIDEO, 900)
        timing.rendered(8300)
        val summary = timing.summary()
        for (text in listOf("FCUP 617", "主清单 23", "分清单 52", "首视频分片 242",
            "解码器初始化 12", "首帧解码约 23", "首帧回调 352", "物理显示不可测")) {
            assertTrue(summary, summary.contains(text))
        }
        assertFalse(summary.contains("private"))
    }

    @Test fun missingOrInvalidTimingsStayUnknownAndAnotherSourceCannotInjectFcup() {
        val timing = PlaybackStartup(1_000)
        timing.loaded(C.DATA_TYPE_MANIFEST, C.TRACK_TYPE_UNKNOWN, 40, mapOf(
            "X-QuickScreen-FCUP-Ms" to listOf("999"),
        ))
        timing.loaded(C.DATA_TYPE_MEDIA, C.TRACK_TYPE_AUDIO, 600)
        timing.firstInput(1_010)
        timing.firstOutput(1_009)
        timing.rendered(999)
        val summary = timing.summary()
        for (label in listOf("FCUP", "主清单", "分清单", "首视频分片", "首帧解码约", "首帧回调")) {
            assertTrue(summary, summary.contains("$label —"))
        }
    }
}
