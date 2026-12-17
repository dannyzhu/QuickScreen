package com.quickscreen.tv.airplay

import android.util.Log
import android.view.KeyEvent
import androidx.annotation.OptIn
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow

internal fun shouldAcceptVideoRemoteCommand(
    cmd: HlsRemoteCommand,
    activeSessionId: String?,
    activeMode: String?,
): Boolean = !activeSessionId.isNullOrBlank() &&
    cmd.sessionId == activeSessionId &&
    cmd.sourceMode == activeMode

internal sealed interface PlayerErrorOutcome {
    data class RetryStrictAvc(val osdHint: String) : PlayerErrorOutcome
    data class AutoExit(val reason: String, val errorToast: String) : PlayerErrorOutcome
}

internal fun resolvePlayerErrorOutcome(
    retriedWithStrictAvc: Boolean,
    errorCodeName: String,
): PlayerErrorOutcome {
    val cleanCode = errorCodeName.trim().ifBlank { "UNKNOWN" }
    return if (!retriedWithStrictAvc) {
        PlayerErrorOutcome.RetryStrictAvc("正在切换 H.264 兼容模式重试…")
    } else {
        PlayerErrorOutcome.AutoExit(
            reason = "player_error:$cleanCode",
            errorToast = "视频无法播放（${cleanCode}，可能受加密限制或格式不支持），已自动返回待机",
        )
    }
}

/**
 * AirPlay HLS/MP4 Direct Video Player backed by AndroidX Media3 ExoPlayer with TV D-pad controls
 * and bidirectional AirPlay playback reporting + remote scrub/rate/stop handling.
 */
@OptIn(UnstableApi::class)
@Composable
fun AirPlayVideoPlayerScreen(
    mediaUrl: String,
    activeSessionId: String = "",
    activeMode: String = "",
    startPositionMs: Long = 0L,
    remoteCommands: Flow<HlsRemoteCommand> = emptyFlow(),
    onPlaybackStateReport: (isPlaying: Boolean, positionMs: Long, durationMs: Long) -> Unit = { _, _, _ -> },
    onExit: (reason: String, errorToast: String?) -> Unit,
) {
    val context = LocalContext.current
    var osdVisible by remember { mutableStateOf(true) }
    var osdHint by remember { mutableStateOf("播放中 · OK 暂停 · 左右 ±10s · Menu 运维 · 返回退出") }
    var isPlaying by remember { mutableStateOf(true) }
    var positionMs by remember { mutableLongStateOf(startPositionMs) }
    var lastNonZeroVolume by remember(mediaUrl) { mutableFloatStateOf(1.0f) }
    var playbackErrorText by remember(mediaUrl) { mutableStateOf<String?>(null) }
    var retriedWithStrictAvc by remember(mediaUrl) { mutableStateOf(false) }

    val player = remember(mediaUrl, startPositionMs) {
        val httpDataSourceFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(10_000)
            .setReadTimeoutMs(15_000)
        val dataSourceFactory = DefaultDataSource.Factory(context, httpDataSourceFactory)
        val mediaSourceFactory = DefaultMediaSourceFactory(dataSourceFactory)
        val renderersFactory = DefaultRenderersFactory(context).setEnableDecoderFallback(true)
        val mediaItemBuilder = MediaItem.Builder().setUri(mediaUrl)
        if (M3U8_URL_REGEX.containsMatchIn(mediaUrl)) {
            mediaItemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)
        }
        ExoPlayer.Builder(context, renderersFactory)
            .setMediaSourceFactory(mediaSourceFactory)
            .build()
            .apply {
                trackSelectionParameters = trackSelectionParameters
                    .buildUpon()
                    .setPreferredVideoMimeTypes(MimeTypes.VIDEO_H264, MimeTypes.VIDEO_H265)
                    .build()
                setMediaItem(mediaItemBuilder.build())
                if (startPositionMs > 0L) seekTo(startPositionMs)
                playWhenReady = true
                prepare()
            }
    }

    LaunchedEffect(player, remoteCommands, activeSessionId, activeMode) {
        remoteCommands.collect { cmd ->
            if (!shouldAcceptVideoRemoteCommand(cmd, activeSessionId, activeMode)) {
                return@collect
            }
            when (cmd) {
                is HlsRemoteCommand.Scrub -> {
                    player.seekTo(cmd.positionMs)
                    positionMs = cmd.positionMs
                    osdHint = "已定位至 ${formatDuration(cmd.positionMs)}"
                    osdVisible = true
                }
                is HlsRemoteCommand.SetRate -> {
                    if (cmd.rate <= 0.01f) {
                        player.pause()
                        osdHint = "已暂停"
                    } else {
                        player.play()
                        osdHint = "继续播放"
                    }
                    osdVisible = true
                }
                is HlsRemoteCommand.SetVolume -> {
                    val clamped = cmd.volumePercent.coerceIn(0, 100)
                    val gain = clamped / 100f
                    if (gain > 0f) lastNonZeroVolume = gain
                    player.volume = gain
                    osdHint = "音量 $clamped%"
                    osdVisible = true
                }
                is HlsRemoteCommand.SetMuted -> {
                    if (cmd.muted) {
                        if (player.volume > 0f) lastNonZeroVolume = player.volume
                        player.volume = 0f
                        osdHint = "已静音"
                    } else {
                        player.volume = lastNonZeroVolume.coerceIn(0.05f, 1.0f)
                        osdHint = "取消静音"
                    }
                    osdVisible = true
                }
                is HlsRemoteCommand.Stop -> {
                    onExit("player_exit", null)
                }
            }
        }
    }

    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onRenderedFirstFrame() {
                playbackErrorText = null
            }

            override fun onIsPlayingChanged(playing: Boolean) {
                isPlaying = playing
                onPlaybackStateReport(playing, player.currentPosition, player.duration.coerceAtLeast(0L))
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_READY) {
                    playbackErrorText = null
                } else if (playbackState == Player.STATE_ENDED) {
                    onPlaybackStateReport(false, player.duration.coerceAtLeast(0L), player.duration.coerceAtLeast(0L))
                    onExit("player_exit", null)
                }
            }

            override fun onPlayerError(error: PlaybackException) {
                Log.w("AirPlayVideoPlayer", "Playback error (${error.errorCodeName}): ${error.message}", error)
                when (val outcome = resolvePlayerErrorOutcome(retriedWithStrictAvc, error.errorCodeName)) {
                    is PlayerErrorOutcome.RetryStrictAvc -> {
                        retriedWithStrictAvc = true
                        player.trackSelectionParameters = player.trackSelectionParameters
                            .buildUpon()
                            .setPreferredVideoMimeTypes(MimeTypes.VIDEO_H264)
                            .setMaxVideoSize(1920, 1080)
                            .build()
                        val resumePos = maxOf(positionMs, player.currentPosition.coerceAtLeast(0L))
                        if (resumePos > 0L) player.seekTo(resumePos)
                        player.prepare()
                        player.play()
                        osdHint = outcome.osdHint
                        osdVisible = true
                    }
                    is PlayerErrorOutcome.AutoExit -> {
                        playbackErrorText = outcome.errorToast
                        onPlaybackStateReport(false, positionMs, 0L)
                        onExit(outcome.reason, outcome.errorToast)
                    }
                }
            }
        }
        player.addListener(listener)
        onDispose {
            player.removeListener(listener)
            player.stop()
            player.clearVideoSurface()
            player.release()
        }
    }

    LaunchedEffect(osdVisible, osdHint) {
        if (osdVisible) {
            delay(3_000)
            osdVisible = false
        }
    }

    LaunchedEffect(player) {
        while (true) {
            delay(1_000)
            positionMs = player.currentPosition
            onPlaybackStateReport(player.isPlaying, positionMs, player.duration.coerceAtLeast(0L))
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .focusable()
            .onKeyEvent { keyEvent ->
                if (keyEvent.type != KeyEventType.KeyDown) return@onKeyEvent false
                when (keyEvent.nativeKeyEvent.keyCode) {
                    KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                        if (player.isPlaying) {
                            player.pause()
                            osdHint = "已暂停"
                        } else {
                            player.play()
                            osdHint = "继续播放"
                        }
                        osdVisible = true
                        true
                    }
                    KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_MEDIA_REWIND -> {
                        val target = (player.currentPosition - 10_000L).coerceAtLeast(0L)
                        player.seekTo(target)
                        osdHint = "快退 10 秒"
                        osdVisible = true
                        true
                    }
                    KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> {
                        val dur = player.duration.takeIf { it > 0L } ?: Long.MAX_VALUE
                        val target = (player.currentPosition + 10_000L).coerceAtMost(dur)
                        player.seekTo(target)
                        osdHint = "快进 10 秒"
                        osdVisible = true
                        true
                    }
                    KeyEvent.KEYCODE_BACK -> {
                        onExit("player_exit", null)
                        true
                    }
                    else -> false
                }
            },
    ) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                PlayerView(ctx).apply {
                    this.player = player
                    useController = false
                }
            },
            update = { view -> view.player = player },
            onRelease = { view -> view.player = null },
        )

        val errorMessage = playbackErrorText
        if (errorMessage != null) {
            Box(
                modifier = Modifier
                    .align(Alignment.Center)
                    .padding(horizontal = 48.dp)
                    .background(Color(0xE60F172A), RoundedCornerShape(16.dp))
                    .padding(horizontal = 28.dp, vertical = 20.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = errorMessage,
                    color = Color(0xFFFCA5A5),
                    fontSize = 20.sp,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                )
            }
        }

        if (osdVisible) {
            Row(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 36.dp)
                    .background(Color(0xCC0F172A), RoundedCornerShape(999.dp))
                    .padding(horizontal = 24.dp, vertical = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = if (isPlaying) "▶" else "⏸",
                    color = Color.White,
                    fontSize = 18.sp,
                )
                Text(
                    text = "$osdHint  (${formatDuration(positionMs)})",
                    color = Color.White,
                    fontSize = 16.sp,
                )
            }
        }
    }
}

private val M3U8_URL_REGEX = Regex("(?i)\\.m3u8($|[?#&])")

private fun formatDuration(ms: Long): String {
    val totalSec = (ms / 1_000L).coerceAtLeast(0L)
    val min = totalSec / 60
    val sec = totalSec % 60
    return "%02d:%02d".format(min, sec)
}
