package com.quickscreen.tv.airplay

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import coil.request.CachePolicy
import coil.request.ImageRequest
import com.quickscreen.tv.config.ConfigBounds
import kotlinx.coroutines.delay

// One per media generation, not per decoder. An ABR switch, pause, seek or
// surface recovery must never paint a loading screen over the last good frame.
internal class StartupPreview {
    var waiting by mutableStateOf(true)
        private set
    var artwork by mutableStateOf<ByteArray?>(null)
        private set

    fun offer(data: ByteArray?) {
        if (!waiting || data == null || data.size !in 8..2_097_152) return
        // Only embedded raster artwork. Never fetch an artwork URI on a public display.
        val jpeg = data[0] == (-1).toByte() && data[1] == (-40).toByte() && data[2] == (-1).toByte()
        val png = data[0] == (-119).toByte() && data.decodeToString(1, 4) == "PNG"
        val webp = data.size >= 12 && data.decodeToString(0, 4) == "RIFF" && data.decodeToString(8, 12) == "WEBP"
        if (jpeg || png || webp) artwork = data
    }

    fun rendered() {
        waiting = false
        artwork = null
    }
}

@Composable
internal fun VideoLoadingScreen(artwork: ByteArray?, paused: Boolean, scalePct: Int) {
    val context = LocalContext.current
    BoxWithConstraints(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        // Match the desktop receivers. Keep small windows legible, and size
        // the spinner from the same em as the text even with system font scaling.
        val unit = maxWidth.coerceAtLeast(960.dp)
        val em = unit * (0.0186f * scalePct.coerceIn(ConfigBounds.LOADING_SCALE_RANGE) / 100f)
        val font = with(LocalDensity.current) { em.toSp() }
        val iconWidth = maxWidth * 0.06f
        val gap = maxWidth * 0.017f
        var hasCover by remember(artwork) { mutableStateOf(false) }
        Canvas(Modifier.fillMaxSize()) {
            if (size.isEmpty()) return@Canvas
            val origin = Offset(size.width / 2, size.height * .43f)
            val radius = size.width * .77f
            val gradient = Brush.radialGradient(
                0f to Color(0xFFF3F4F6), .55f to Color(0xFFE6E8EC), 1f to Color(0xFFD4D6DB),
                center = origin, radius = radius,
            )
            scale(1f, size.height * .92f / radius, origin) { drawCircle(gradient, radius, origin) }
        }
        if (artwork != null) {
            val cover = remember(context, artwork) {
                ImageRequest.Builder(context).data(artwork).size(1280, 720)
                    .memoryCachePolicy(CachePolicy.DISABLED).diskCachePolicy(CachePolicy.DISABLED)
                    .build()
            }
            AsyncImage(cover, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit,
                onSuccess = { hasCover = true }, onError = { hasCover = false })
        }
        Column(
            modifier = if (hasCover) Modifier.align(Alignment.BottomCenter).padding(bottom = maxHeight * .08f)
                else Modifier,
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            if (!hasCover) {
                AirPlayMark(iconWidth)
                Spacer(Modifier.height(gap))
            }
            val shape = RoundedCornerShape(50)
            Row(
                // Elevation shadows show through translucent surfaces on TV.
                // Draw a subtle edge beneath the pill without darkening its fill.
                Modifier.drawBehind {
                    drawRoundRect(
                        color = Color(0x0A1B2330), topLeft = Offset(0f, 1.dp.toPx()),
                        size = size, cornerRadius = CornerRadius(size.height / 2),
                        style = Stroke(width = 2.dp.toPx()),
                    )
                }.background(Color(0xB8FFFFFF), shape)
                    .padding(horizontal = em * 1.13f, vertical = em * .54f),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (!paused) LoadingSpinner(em)
                Text(
                    if (paused) "已暂停" else "正在加载视频…",
                    Modifier.padding(start = if (paused) 0.dp else em * .58f),
                    color = Color(0xFF45454B), fontSize = font, lineHeight = font * 1.4f,
                    fontWeight = FontWeight.Medium, maxLines = 1,
                )
            }
        }
    }
}

@Composable
private fun AirPlayMark(width: Dp) {
    Canvas(Modifier.size(width, width * .75f)) {
        val ink = Color(0xFF717580)
        scale(size.width / 64f, size.height / 48f, Offset.Zero) {
            drawPath(Path().apply {
                moveTo(18f, 37f); lineTo(8f, 37f); quadraticTo(3f, 37f, 3f, 32f)
                lineTo(3f, 8f); quadraticTo(3f, 3f, 8f, 3f)
                lineTo(56f, 3f); quadraticTo(61f, 3f, 61f, 8f)
                lineTo(61f, 32f); quadraticTo(61f, 37f, 56f, 37f); lineTo(46f, 37f)
            }, ink, style = Stroke(width = 3.3f, cap = StrokeCap.Round))
            drawPath(Path().apply {
                moveTo(31f, 28f); quadraticTo(32f, 26.8f, 33f, 28f)
                lineTo(46f, 44f); quadraticTo(47f, 45.65f, 45f, 45.65f)
                lineTo(19f, 45.65f); quadraticTo(17f, 45.65f, 18f, 44f); close()
            }, ink)
        }
    }
}

@Composable
private fun LoadingSpinner(em: Dp) {
    var phase by remember { mutableIntStateOf(0) }
    LaunchedEffect(Unit) {
        while (true) {
            delay(110)
            phase = (phase + 1) % 8
        }
    }
    Canvas(Modifier.size(em)) {
        val d = size.width
        repeat(8) { i ->
            rotate((phase + i) * 45f) {
                drawLine(Color(0xFF65666C), Offset(d / 2, d * .05f), Offset(d / 2, d * .22f),
                    strokeWidth = d * .1f, cap = StrokeCap.Round, alpha = .17f + i * .115f)
            }
        }
    }
}
