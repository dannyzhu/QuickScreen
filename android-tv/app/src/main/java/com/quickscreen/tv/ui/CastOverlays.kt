package com.quickscreen.tv.ui

import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay

/**
 * Pure full-screen zero-watermark hardware decode SurfaceView host inside an aspect-ratio
 * letterboxing Box so 16:10, portrait, or app-window streams never stretch,
 * plus waiting-for-first-frame feedback (with 6s D-Pad recovery actions), brief playing badge,
 * 15-second RECONNECT_GRACE dimmed overlay, and transient top-right OSD pill.
 */
@Composable
fun CastVideoSurfaceScreen(
    videoWidth: Int,
    videoHeight: Int,
    isGracePeriod: Boolean,
    graceRemainingSec: Int,
    hasFirstFrame: Boolean,
    activeCaster: String?,
    onRequestKeyframeRetry: () -> Unit,
    onReturnToStandby: () -> Unit,
    onSurfaceAvailable: (Surface) -> Unit,
    onSurfaceDestroyed: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val latestOnAvailable = rememberUpdatedState(onSurfaceAvailable)
    val latestOnDestroyed = rememberUpdatedState(onSurfaceDestroyed)
    val aspect = if (videoWidth > 0 && videoHeight > 0) {
        (videoWidth.toFloat() / videoHeight.toFloat()).coerceIn(0.35f, 4.0f)
    } else {
        16f / 9f
    }

    var showFirstFrameStallActions by remember(activeCaster) { mutableStateOf(false) }
    var showPlayingPill by remember(activeCaster) { mutableStateOf(false) }
    val retryFocusRequester = remember { FocusRequester() }

    LaunchedEffect(hasFirstFrame, isGracePeriod, activeCaster) {
        if (!hasFirstFrame && !isGracePeriod) {
            showFirstFrameStallActions = false
            delay(6_000L)
            showFirstFrameStallActions = true
        } else {
            showFirstFrameStallActions = false
        }
    }

    LaunchedEffect(showFirstFrameStallActions) {
        if (showFirstFrameStallActions) {
            runCatching { retryFocusRequester.requestFocus() }
        }
    }

    LaunchedEffect(hasFirstFrame, isGracePeriod) {
        if (hasFirstFrame && !isGracePeriod) {
            showPlayingPill = true
            delay(2_200L)
            showPlayingPill = false
        } else {
            showPlayingPill = false
        }
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(Color.Black),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .aspectRatio(aspect, matchHeightConstraintsFirst = false)
                .fillMaxSize(),
            contentAlignment = Alignment.Center,
        ) {
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { ctx ->
                    SurfaceView(ctx).apply {
                        holder.addCallback(object : SurfaceHolder.Callback {
                            override fun surfaceCreated(holder: SurfaceHolder) {
                                latestOnAvailable.value(holder.surface)
                            }

                            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

                            override fun surfaceDestroyed(holder: SurfaceHolder) {
                                latestOnDestroyed.value()
                            }
                        })
                    }
                },
            )
        }

        // Waiting for first decoded video frame (distinct from active playback)
        AnimatedVisibility(
            visible = !isGracePeriod && !hasFirstFrame,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier.align(Alignment.Center),
        ) {
            Column(
                modifier = Modifier
                    .clip(RoundedCornerShape(20.dp))
                    .background(Color(0xE00F172A))
                    .padding(horizontal = 32.dp, vertical = 24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text(
                    text = "已连接，正在等待首帧画面…",
                    color = Color.White,
                    fontSize = 20.sp,
                    fontWeight = FontWeight.SemiBold,
                )
                if (!activeCaster.isNullOrBlank()) {
                    Text(
                        text = "发送端：$activeCaster",
                        color = Color(0xFF94A3B8),
                        fontSize = 14.sp,
                    )
                }
                if (showFirstFrameStallActions) {
                    Text(
                        text = "等待画面超时，可请求关键帧重试或返回待机",
                        color = Color(0xFFFCD34D),
                        fontSize = 14.sp,
                    )
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Button(
                            onClick = onRequestKeyframeRetry,
                            modifier = Modifier.focusRequester(retryFocusRequester),
                        ) {
                            Text("请求关键帧重试")
                        }
                        OutlinedButton(onClick = onReturnToStandby) {
                            Text("返回待机", color = Color.White)
                        }
                    }
                }
            }
        }

        // Brief "播放中" confirmation pill once first frame renders, then fades out cleanly
        AnimatedVisibility(
            visible = showPlayingPill && !isGracePeriod,
            enter = fadeIn(),
            exit = fadeOut(),
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(top = 28.dp, start = 32.dp),
        ) {
            Row(
                modifier = Modifier
                    .clip(RoundedCornerShape(999.dp))
                    .background(Color(0xCC0F172A))
                    .padding(horizontal = 18.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(10.dp)
                        .clip(CircleShape)
                        .background(Color(0xFF4ADE80)),
                )
                Text(
                    text = "播放中",
                    color = Color.White,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }

        if (isGracePeriod) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color(0x55000000)),
            ) {
                Column(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(top = 28.dp, end = 32.dp)
                        .clip(RoundedCornerShape(999.dp))
                        .background(Color(0xDD0F172A))
                        .padding(horizontal = 20.dp, vertical = 10.dp),
                ) {
                    Text(
                        text = "网络波动，正在恢复信号… (${graceRemainingSec}s)",
                        color = Color(0xFFFCD34D),
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            }
        }
    }
}

@Composable
fun TransientOsdToast(
    message: String?,
    modifier: Modifier = Modifier,
) {
    AnimatedVisibility(
        visible = !message.isNullOrBlank(),
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = modifier.padding(top = 28.dp, end = 32.dp),
    ) {
        Box(
            modifier = Modifier
                .clip(RoundedCornerShape(999.dp))
                .background(Color(0xCC0F172A))
                .padding(horizontal = 20.dp, vertical = 10.dp),
        ) {
            Text(
                text = message.orEmpty(),
                color = Color.White,
                fontSize = 15.sp,
                fontWeight = FontWeight.Medium,
            )
        }
    }
}
