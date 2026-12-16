package com.quickscreen.tv.ui

import android.graphics.Bitmap
import android.graphics.Color as AndroidColor
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.quickscreen.tv.config.ConfigBounds

/**
 * Bottom-left configuration QR overlay inside TV overscan safe margins (36dp start, 32dp bottom).
 * Smoothly hides when `hideStandbyQr` is enabled unless temporarily revealed via the remote drawer.
 * Automatically degrades to an offline warning card when LAN IP is unavailable.
 */
@Composable
fun BottomLeftQrOverlay(
    lanIp: String,
    webPort: Int,
    visible: Boolean,
    modifier: Modifier = Modifier,
    qrSizeDp: Int = ConfigBounds.QR_SIZE_DP_DEFAULT,
    showText: Boolean = true,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = modifier.padding(start = 36.dp, bottom = 32.dp),
    ) {
        if (lanIp.isBlank()) {
            Column(
                modifier = Modifier
                    .clip(RoundedCornerShape(14.dp))
                    .background(Color(0xE61E293B))
                    .padding(horizontal = 16.dp, vertical = 12.dp),
            ) {
                Text(
                    text = "未连接局域网",
                    color = Color(0xFFFCA5A5),
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Bold,
                )
                Text(
                    text = "请检查电视网络设置",
                    color = Color(0xFFCBD5E1),
                    fontSize = 12.sp,
                )
            }
        } else {
            val safeSizeDp = qrSizeDp.coerceIn(ConfigBounds.QR_SIZE_DP_MIN, ConfigBounds.QR_SIZE_DP_MAX)
            val bitmapPx = (safeSizeDp * 4).coerceIn(192, 720)
            val cardPadding = (safeSizeDp * 0.11f).coerceIn(3f, 14f).dp
            val cardCorner = (safeSizeDp * 0.16f).coerceIn(5f, 18f).dp
            val url = "http://$lanIp:$webPort/"
            val qrBitmap = remember(url, bitmapPx) { generateQrBitmap(url, bitmapPx) }

            Row(
                modifier = Modifier
                    .clip(RoundedCornerShape(cardCorner))
                    .background(Color.White)
                    .padding(cardPadding),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (qrBitmap != null) {
                    Image(
                        bitmap = qrBitmap.asImageBitmap(),
                        contentDescription = "手机扫码配置大屏",
                        modifier = Modifier.size(safeSizeDp.dp),
                    )
                }
                if (showText) {
                    if (qrBitmap != null) {
                        Spacer(modifier = Modifier.width((safeSizeDp * 0.14f).coerceIn(6f, 12f).dp))
                    }
                    Column(modifier = Modifier.padding(end = 6.dp)) {
                        Text(
                            text = "手机扫码配置大屏",
                            color = Color(0xFF0F172A),
                            fontSize = (safeSizeDp * 0.165f).coerceIn(10f, 20f).sp,
                            fontWeight = FontWeight.Bold,
                        )
                        Text(
                            text = url,
                            color = Color(0xFF475569),
                            fontSize = (safeSizeDp * 0.13f).coerceIn(9f, 15f).sp,
                        )
                    }
                }
            }
        }
    }
}

private fun generateQrBitmap(content: String, sizePx: Int): Bitmap? = runCatching {
    val hints = mapOf(EncodeHintType.MARGIN to 1)
    val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
    val pixels = IntArray(sizePx * sizePx)
    for (y in 0 until sizePx) {
        val row = y * sizePx
        for (x in 0 until sizePx) {
            pixels[row + x] = if (matrix.get(x, y)) AndroidColor.BLACK else AndroidColor.WHITE
        }
    }
    Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888).apply {
        setPixels(pixels, 0, sizePx, 0, 0, sizePx, sizePx)
    }
}.getOrNull()
