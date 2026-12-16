package com.quickscreen.tv.airplay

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
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow

/**
 * AirPlay HLS/MP4 Direct Video Player backed by AndroidX Media3 ExoPlayer with TV D-pad controls
 * and bidirectional AirPlay playback reporting + remote scrub/rate/stop handling.
 */
@OptIn(UnstableApi::class)
@Composable
fun AirPlayVideoPlayerScreen(
    mediaUrl: String,
    startPositionMs: Long = 0L,
    remoteCommands: Flow<HlsRemoteCommand> = emptyFlow(),
    onPlaybackStateReport: (isPlaying: Boolean, positionMs: Long, durationMs: Long) -> Unit = { _, _, _ -> },
    onExit: () -> Unit,
) {
    val context = LocalContext.current
    var osdVisible by remember { mutableStateOf(true) }
    var osdHint by remember { mutableStateOf("播放中 · OK 暂停 · 左右 ±10s · Menu 运维 · 返回退出") }
    var isPlaying by remember { mutableStateOf(true) }
    var positionMs by remember { mutableLongStateOf(startPositionMs) }

    val player = remember(mediaUrl, startPositionMs) {
        ExoPlayer.Builder(context).build().apply {
            setMediaItem(MediaItem.fromUri(mediaUrl))
            if (startPositionMs > 0L) seekTo(startPositionMs)
            playWhenReady = true
            prepare()
        }
    }

    LaunchedEffect(player, remoteCommands) {
        remoteCommands.collect { cmd ->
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
                HlsRemoteCommand.Stop -> {
                    onExit()
                }
            }
        }
    }

    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onIsPlayingChanged(playing: Boolean) {
                isPlaying = playing
                onPlaybackStateReport(playing, player.currentPosition, player.duration.coerceAtLeast(0L))
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (playbackState == Player.STATE_ENDED) {
                    onPlaybackStateReport(false, player.duration.coerceAtLeast(0L), player.duration.coerceAtLeast(0L))
                    onExit()
                }
            }
        }
        player.addListener(listener)
        onDispose {
            player.removeListener(listener)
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
                        onExit()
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
        )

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

private fun formatDuration(ms: Long): String {
    val totalSec = (ms / 1_000L).coerceAtLeast(0L)
    val min = totalSec / 60
    val sec = totalSec % 60
    return "%02d:%02d".format(min, sec)
}
