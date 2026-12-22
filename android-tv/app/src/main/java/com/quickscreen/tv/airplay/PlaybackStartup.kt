@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import androidx.media3.common.C
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.source.LoadEventInfo
import androidx.media3.exoplayer.source.MediaLoadData

// Load durations overlap. FCUP is the relay's own measurement; never add it to
// the player's monotonic clock, or mistake a renderer event for panel scanout.
internal class PlaybackStartup(private val startedMs: Long) : AnalyticsListener {
    private var fcupMs: Long? = null
    private var masterMs: Long? = null
    private var playlistMs: Long? = null
    private var segmentMs: Long? = null
    private var firstRenderMs: Long? = null

    // Written only by the renderer thread; read by the Compose diagnostics loop.
    @Volatile private var initMs: Long? = null
    @Volatile private var inputMs: Long? = null
    @Volatile private var decodeMs: Long? = null
    val hasInput get() = inputMs != null
    val hasOutput get() = decodeMs != null

    override fun onLoadCompleted(
        eventTime: AnalyticsListener.EventTime, loadEventInfo: LoadEventInfo, mediaLoadData: MediaLoadData,
    ) {
        val uri = loadEventInfo.uri
        loaded(
            mediaLoadData.dataType, mediaLoadData.trackType, loadEventInfo.loadDurationMs,
            loadEventInfo.responseHeaders,
            localMaster = mediaLoadData.dataType == C.DATA_TYPE_MANIFEST && uri.path == "/master.m3u8" &&
                uri.host in relayHosts,
        )
    }

    fun loaded(
        dataType: Int, trackType: Int, durationMs: Long,
        headers: Map<String, List<String>> = emptyMap(), localMaster: Boolean = false,
    ) {
        if (durationMs < 0L) return
        if (dataType == C.DATA_TYPE_MANIFEST) {
            if (localMaster && masterMs == null) {
                masterMs = durationMs
                fcupMs = headers.entries.firstOrNull { it.key.equals("X-QuickScreen-FCUP-Ms", true) }
                    ?.value?.firstOrNull()?.trim()?.toLongOrNull()?.takeIf { it >= 0 }
            } else if (!localMaster && masterMs != null && playlistMs == null) {
                playlistMs = durationMs
            }
        } else if (dataType == C.DATA_TYPE_MEDIA && trackType == C.TRACK_TYPE_VIDEO && segmentMs == null) {
            segmentMs = durationMs
        }
    }

    fun decoderInitialized(durationMs: Long) {
        if (!hasOutput) {
            initMs = durationMs.takeIf { it >= 0 }
            inputMs = null
        }
    }

    fun firstInput(atMs: Long) {
        if (!hasInput && atMs >= startedMs) inputMs = atMs
    }

    fun firstOutput(atMs: Long) {
        val input = inputMs ?: return
        if (!hasOutput && atMs >= input) decodeMs = atMs - input
    }

    override fun onRenderedFirstFrame(eventTime: AnalyticsListener.EventTime, output: Any, renderTimeMs: Long) {
        rendered(renderTimeMs)
    }

    fun rendered(atMs: Long) {
        if (firstRenderMs == null && atMs >= startedMs) firstRenderMs = atMs - startedMs
    }

    fun summary(): String {
        fun ms(value: Long?) = value?.toString() ?: "—"
        return "FCUP ${ms(fcupMs)} · 主清单 ${ms(masterMs)} · 分清单 ${ms(playlistMs)} · 首视频分片 ${ms(segmentMs)}\n" +
            "解码器初始化 ${ms(initMs)} · 首帧解码约 ${ms(decodeMs)} · 首帧回调 ${ms(firstRenderMs)} · 物理显示不可测"
    }
}
