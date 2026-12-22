@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import androidx.media3.common.C
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.FALLBACK_TYPE_TRACK
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.FallbackOptions
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.FallbackSelection
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.LoadErrorInfo

internal data class HlsLoadPlan(val retryMs: Long? = null, val excludeMs: Long? = null) {
    companion object {
        const val STOP = C.TIME_UNSET
    }
}

internal val relayHosts = setOf("localhost", "127.0.0.1", "[::1]")
private const val MAX_PENDING_RETRIES = 9

internal fun hlsLoadPlan(
    localPlaylist: Boolean, media: Boolean, status: Int?, errorCount: Int, hasAlternative: Boolean,
    retryAfterSeconds: Long? = null,
): HlsLoadPlan? {
    if (media && hasAlternative && status in setOf(403, 404, 410, 500, 502, 503, 504)) {
        return HlsLoadPlan(excludeMs = 15_000L)
    }
    if (!localPlaylist) return null
    if (status == 404) return HlsLoadPlan(HlsLoadPlan.STOP, 30_000L.takeIf { hasAlternative })
    if (status != 503) return null
    // A pending response with an explicit wait allows another variant
    // immediately, while still respecting Retry-After on this playlist.
    val retryAfter = retryAfterSeconds?.coerceIn(0L, 2L)?.times(1_000L) ?: 0L
    val delay = when {
        errorCount <= 1 -> 150L
        errorCount == 2 -> 350L
        errorCount <= MAX_PENDING_RETRIES -> 1_000L
        else -> HlsLoadPlan.STOP
    }
    return HlsLoadPlan(
        if (delay == HlsLoadPlan.STOP) delay else maxOf(delay, retryAfter),
        2_000L.takeIf { hasAlternative && (errorCount >= 2 || retryAfter > 0L) },
    )
}

// UxPlay serves a local master while the phone supplies individual media
// playlists. A pending variant must not blacklist the codec or reset the player.
internal class AirPlayHlsPolicy : DefaultLoadErrorHandlingPolicy() {
    override fun getMinimumLoadableRetryCount(dataType: Int): Int =
        if (dataType == C.DATA_TYPE_MANIFEST) MAX_PENDING_RETRIES
        else super.getMinimumLoadableRetryCount(dataType)

    private fun LoadErrorInfo.plan(alternative: Boolean): HlsLoadPlan? {
        val uri = loadEventInfo.uri
        val response = exception as? HttpDataSource.InvalidResponseCodeException ?: return null
        return hlsLoadPlan(
            localPlaylist = mediaLoadData.dataType == C.DATA_TYPE_MANIFEST &&
                uri.host in relayHosts,
            media = mediaLoadData.dataType == C.DATA_TYPE_MEDIA && mediaLoadData.trackType == C.TRACK_TYPE_VIDEO,
            status = response.responseCode,
            retryAfterSeconds = response.headerFields.entries.firstOrNull { it.key.equals("Retry-After", true) }
                ?.value?.firstOrNull()?.trim()?.toLongOrNull(),
            errorCount = errorCount, hasAlternative = alternative,
        )
    }

    override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorInfo): Long =
        loadErrorInfo.plan(false)?.retryMs ?: super.getRetryDelayMsFor(loadErrorInfo)

    override fun getFallbackSelectionFor(
        fallbackOptions: FallbackOptions, loadErrorInfo: LoadErrorInfo,
    ): FallbackSelection? {
        val plan = loadErrorInfo.plan(fallbackOptions.isFallbackAvailable(FALLBACK_TYPE_TRACK))
            ?: return super.getFallbackSelectionFor(fallbackOptions, loadErrorInfo)
        return plan.excludeMs?.let { FallbackSelection(FALLBACK_TYPE_TRACK, it) }
    }
}

// A single-codec or manually selected group may have no adaptive alternatives.
// Retry with the original master minus just the failed rendition. Never guess
// from the current video format: an audio, key or subtitle URL may have failed.
internal fun excludeFailedVariant(ids: List<String>, failed: String, excluded: Set<String>): Set<String>? {
    if (failed !in ids || failed in excluded || excluded.size >= 3) return null
    val next = excluded + failed
    return next.takeIf { ids.any { id -> id !in next } }
}
