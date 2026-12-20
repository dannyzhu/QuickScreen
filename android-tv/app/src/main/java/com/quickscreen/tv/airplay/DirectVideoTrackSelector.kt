@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import android.content.Context
import androidx.media3.common.C
import androidx.media3.common.TrackGroup
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.exoplayer.RendererCapabilities
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.trackselection.ExoTrackSelection

internal data class VideoOption(val track: VideoVariant, val group: TrackGroup, val index: Int) {
    fun override() = TrackSelectionOverride(group, index)
}

/** Snapshot renderer support before selection. FORMAT_HANDLED alone includes software decoders. */
internal class DirectVideoTrackSelector(context: Context, private val playlist: HdrOutput) : DefaultTrackSelector(context) {
    @Volatile var options: List<VideoOption> = emptyList()
        private set

    override fun selectVideoTrack(
        mappedTrackInfo: MappedTrackInfo,
        rendererFormatSupports: Array<Array<IntArray>>,
        mixedMimeTypeSupports: IntArray,
        params: Parameters,
    ): android.util.Pair<ExoTrackSelection.Definition, Int>? {
        val candidates = buildList {
            for (renderer in 0 until mappedTrackInfo.rendererCount) {
                if (mappedTrackInfo.getRendererType(renderer) != C.TRACK_TYPE_VIDEO) continue
                val groups = mappedTrackInfo.getTrackGroups(renderer)
                for (group in 0 until groups.length) {
                    val mediaGroup = groups[group]
                    for (index in 0 until mediaGroup.length) {
                        val format = mediaGroup.getFormat(index)
                        if ((format.roleFlags and C.ROLE_FLAG_TRICK_PLAY) != 0) continue
                        val caps = rendererFormatSupports[renderer][group][index]
                        val track = VideoVariant(
                            format.sampleMimeType, format.width, format.height,
                            RendererCapabilities.getFormatSupport(caps) == C.FORMAT_HANDLED,
                            RendererCapabilities.getHardwareAccelerationSupport(caps) ==
                                RendererCapabilities.HARDWARE_ACCELERATION_SUPPORTED,
                            format.frameRate, playlist.isHdr(format), format.averageBitrate, format.peakBitrate,
                        )
                        add(VideoOption(track, mediaGroup, index))
                    }
                }
            }
        }
        options = candidates
        val limits = VideoLimits(params.maxVideoWidth, params.maxVideoHeight)
        val playable = candidates.map { it.track }.filter(limits::allows)
        playlist.hasUhd = playable.any { it.width > 1920 || it.height > 1080 }
        // Preserve explicit fallback policy. The automatic path chooses a codec family
        // once per ladder, leaving bandwidth estimation and segment switching to Media3.
        val preferred = if (params.preferredVideoMimeTypes.isEmpty()) limits.choose(playable).preferred else null
        val selection = preferred?.let { params.buildUpon().setPreferredVideoMimeTypes(it).build() } ?: params
        return super.selectVideoTrack(mappedTrackInfo, rendererFormatSupports, mixedMimeTypeSupports, selection)
    }
}
