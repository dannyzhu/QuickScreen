package com.quickscreen.tv.ui

import android.graphics.Bitmap
import com.quickscreen.tv.airplay.AirPlayAvailability
import com.quickscreen.tv.config.ConfigBounds
import com.quickscreen.tv.config.DEFAULT_WEB_PORT
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.web.BrandStylePreview
import java.util.Locale
import kotlin.math.PI
import kotlin.math.sin

data class EffectiveBrandStyle(
    val logoHeightDp: Int,
    val titleFontSizeSp: Int,
    val timeFontSizeSp: Int,
    val dateFontSizeSp: Int,
    val roomFontSizeSp: Int,
    val infoAlign: String,
    val panelWidthPct: Int = ConfigBounds.PANEL_WIDTH_PCT_DEFAULT,
    val panelMarginTopDp: Int = ConfigBounds.PANEL_MARGIN_TOP_DEFAULT,
    val panelMarginBottomDp: Int = ConfigBounds.PANEL_MARGIN_BOTTOM_DEFAULT,
    val panelMarginLeftDp: Int = ConfigBounds.PANEL_MARGIN_LEFT_DEFAULT,
    val panelMarginRightDp: Int = ConfigBounds.PANEL_MARGIN_RIGHT_DEFAULT,
    val panelBgOpacityPct: Int = ConfigBounds.PANEL_BG_OPACITY_DEFAULT,
    val qrSizeDp: Int = ConfigBounds.QR_SIZE_DP_DEFAULT,
    val qrShowText: Boolean = true,
)

data class ConnectTargetLines(
    val primary: String,
    val secondary: String?,
)

data class PixelShiftOffset(
    val xDp: Float = 0f,
    val yDp: Float = 0f,
)

enum class TvNetworkTransport {
    WIFI,
    ETHERNET,
    OTHER,
    DISCONNECTED,
}

data class TvNetworkConnectionInfo(
    val transport: TvNetworkTransport = TvNetworkTransport.DISCONNECTED,
    val ssid: String? = null,
    val bandLabel: String? = null,
    val linkSpeedMbps: Int? = null,
)

internal fun sanitizeWifiSsid(raw: String?): String? {
    val cleaned = raw?.trim()?.removePrefix("\"")?.removeSuffix("\"")?.trim() ?: return null
    if (cleaned.isEmpty()) return null
    if (cleaned.equals("<unknown ssid>", ignoreCase = true)) return null
    if (cleaned.equals("0x", ignoreCase = true)) return null
    return cleaned
}

data class QuickScreenUiState(
    val config: QuickScreenConfig = QuickScreenConfig(),
    val preview: BrandStylePreview? = null,
    // Do not pass sender identities or media URLs to the public standby screen.
    val activePin: String? = null,
    val isBusy: Boolean = false,
    val lanIp: String = "",
    val webPort: Int = DEFAULT_WEB_PORT,
    val directPort: Int = 9870,
    val directListening: Boolean = false,
    val airplayAvailability: AirPlayAvailability = AirPlayAvailability(),
    val quickCode: String? = null,
    val appVersion: String = "1.0.0",
    val sampledRightLuminance: Float = 0.2f,
    val osdToastMessage: String? = null,
    val recoveryWarning: String? = null,
    val remoteDrawerOpen: Boolean = false,
    val temporaryShowQr: Boolean = false,
    val pixelShift: PixelShiftOffset = PixelShiftOffset(),
    val directCertSha256: String? = null,
    val pairingExpirationsMs: List<Long> = emptyList(),
    val decodedWallpaper: Pair<Int, Int>? = null,
    val uhdStandby: Boolean = false,
    val glWallpaper: Boolean = false,
    val wallpaperHdrOutput: String? = null,
    val wallpaperSource: String? = null,
    val displayWidth: Int = 1920,
    val displayHeight: Int = 1080,
    val displayRefreshHz: Int = 60,
    val networkInfo: TvNetworkConnectionInfo = TvNetworkConnectionInfo(),
) {
    val effectiveStyle: EffectiveBrandStyle
        get() = EffectiveBrandStyle(
            logoHeightDp = preview?.logoHeightDp ?: config.brand.logoHeightDp,
            titleFontSizeSp = preview?.titleFontSizeSp ?: config.brand.titleFontSizeSp,
            timeFontSizeSp = preview?.timeFontSizeSp ?: config.display.timeFontSizeSp,
            dateFontSizeSp = preview?.dateFontSizeSp ?: config.display.dateFontSizeSp,
            roomFontSizeSp = preview?.roomFontSizeSp ?: config.room.roomFontSizeSp,
            infoAlign = preview?.infoAlign ?: config.display.infoAlign,
            panelWidthPct = preview?.panelWidthPct ?: config.display.panelWidthPct,
            panelMarginTopDp = preview?.panelMarginTopDp ?: config.display.panelMarginTopDp,
            panelMarginBottomDp = preview?.panelMarginBottomDp ?: config.display.panelMarginBottomDp,
            panelMarginLeftDp = preview?.panelMarginLeftDp ?: config.display.panelMarginLeftDp,
            panelMarginRightDp = preview?.panelMarginRightDp ?: config.display.panelMarginRightDp,
            panelBgOpacityPct = preview?.panelBgOpacityPct ?: config.display.panelBgOpacityPct,
            qrSizeDp = preview?.qrSizeDp ?: config.display.qrSizeDp,
            qrShowText = preview?.qrShowText ?: config.display.qrShowText,
        )

    /**
     * Resolves whether the info card should render in light glass mode vs dark glass mode
     * for WCAG AA (>= 4.5:1) contrast when `card_theme == "auto"`.
     */
    val useLightCardTheme: Boolean
        get() = when (config.display.cardTheme) {
            "light" -> true
            "dark" -> false
            else -> sampledRightLuminance >= 0.58f
        }

    /**
     * Unified discovery name shown in iOS AirPlay and macOS QuickScreen lists.
     */
    val resolvedDiscoveryName: String
        get() = config.resolvedBroadcastName()

    /**
     * Always provides a clean two-line connect target: Quick-Connect Code + IP:Port when encodable,
     * otherwise an explicit direct IP:Port fallback without truncating either line.
     */
    val connectTargetLines: ConnectTargetLines?
        get() = when {
            lanIp.isBlank() -> null
            !quickCode.isNullOrBlank() -> ConnectTargetLines(
                primary = "电脑快连码  $quickCode",
                secondary = "IP 地址  $lanIp:$directPort",
            )
            else -> ConnectTargetLines(
                primary = "电脑直连地址",
                secondary = "$lanIp:$directPort",
            )
        }

    /**
     * Backwards-compatible single-string representation of [connectTargetLines].
     */
    val connectTargetLabel: String?
        get() = connectTargetLines?.let { lines ->
            "${lines.primary}${lines.secondary?.let { "\n$it" }.orEmpty()}"
        }

    val isQrVisible: Boolean
        get() = !config.security.hideStandbyQr || temporaryShowQr

    val formattedDirectCertFingerprint: String?
        get() = formatCertFingerprintBlocks(directCertSha256)

    val formattedDisplayResolution: String
        get() {
            val w = maxOf(displayWidth, displayHeight).takeIf { it > 0 } ?: 1920
            val h = minOf(displayWidth, displayHeight).takeIf { it > 0 } ?: 1080
            val hz = displayRefreshHz.takeIf { it > 0 } ?: 60
            return when {
                w >= 7680 && h >= 4320 -> "8K ${w}×${h}@${hz}Hz"
                w >= 6016 && h >= 3384 -> "6K ${w}×${h}@${hz}Hz"
                w >= 5120 && h >= 2880 -> "5K ${w}×${h}@${hz}Hz"
                w >= 3840 && h >= 2160 -> "4K ${w}×${h}@${hz}Hz"
                w >= 2560 && h >= 1440 -> "2K ${w}×${h}@${hz}Hz"
                w >= 1920 && h >= 1080 -> "1080p ${w}×${h}@${hz}Hz"
                w >= 1280 && h >= 720 -> "720p ${w}×${h}@${hz}Hz"
                else -> "${w}×${h}@${hz}Hz"
            }
        }

    val formattedNetworkSummary: String
        get() = when {
            networkInfo.transport == TvNetworkTransport.WIFI -> {
                val effectiveSsid = sanitizeWifiSsid(networkInfo.ssid)
                    ?: config.display.wifiSsid.trim().takeIf { it.isNotBlank() }
                val band = networkInfo.bandLabel?.takeIf { it.isNotBlank() }
                when {
                    effectiveSsid != null && band != null -> "Wi-Fi: $effectiveSsid ($band)"
                    effectiveSsid != null -> "Wi-Fi: $effectiveSsid"
                    band != null -> "Wi-Fi 已连接 ($band)"
                    else -> "Wi-Fi 已连接"
                }
            }
            networkInfo.transport == TvNetworkTransport.ETHERNET -> "有线网络已连接"
            networkInfo.transport == TvNetworkTransport.OTHER || lanIp.isNotBlank() -> "局域网已连接"
            else -> "网络未连接"
        }

    val displayAndNetworkSummary: String
        get() = "$formattedDisplayResolution · $formattedNetworkSummary"
}

/**
 * Formats a 64-char SHA-256 hex fingerprint into readable 4-char uppercase blocks (2 lines of 8 blocks)
 * so macOS users can visually verify TV identity during R5 certificate re-trust.
 */
fun formatCertFingerprintBlocks(sha256Hex: String?): String? {
    val clean = sha256Hex
        ?.replace(":", "")
        ?.replace(" ", "")
        ?.trim()
        ?.uppercase(Locale.US)
        ?.takeIf { it.isNotEmpty() }
        ?: return null
    val blocks = clean.chunked(4)
    return if (blocks.size > 8) {
        blocks.chunked(8).joinToString("\n") { line -> line.joinToString(" ") }
    } else {
        blocks.joinToString(" ")
    }
}

/**
 * Computes average relative luminance (0.0 .. 1.0) of the right 40% region of a wallpaper bitmap.
 */
fun computeRightRegionLuminance(bitmap: Bitmap): Float {
    val startX = (bitmap.width * 0.6f).toInt().coerceIn(0, (bitmap.width - 1).coerceAtLeast(0))
    val stepX = ((bitmap.width - startX) / 24).coerceAtLeast(1)
    val stepY = (bitmap.height / 24).coerceAtLeast(1)
    var sum = 0.0
    var count = 0
    var y = 0
    while (y < bitmap.height) {
        var x = startX
        while (x < bitmap.width) {
            val pixel = bitmap.getPixel(x, y)
            val r = ((pixel shr 16) and 0xFF) / 255.0
            val g = ((pixel shr 8) and 0xFF) / 255.0
            val b = (pixel and 0xFF) / 255.0
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            count += 1
            x += stepX
        }
        y += stepY
    }
    return if (count == 0) 0.2f else (sum / count).toFloat()
}

/**
 * 60-second OLED burn-in protection micro-shift along a smooth ±3dp Lissajous curve.
 */
fun computeLissajousShift(tickIndex: Long, amplitudeDp: Float = 3f): PixelShiftOffset {
    val phase = (tickIndex % 360L) * (2.0 * PI / 360.0)
    val dx = (sin(3.0 * phase + PI / 2.0) * amplitudeDp).toFloat()
    val dy = (sin(2.0 * phase) * amplitudeDp).toFloat()
    return PixelShiftOffset(dx, dy)
}
