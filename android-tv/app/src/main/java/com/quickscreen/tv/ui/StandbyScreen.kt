package com.quickscreen.tv.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import coil.request.ImageRequest
import com.quickscreen.tv.coordinator.CastState
import kotlinx.coroutines.delay
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

internal data class StandbyShiftOffsets(
    val wallpaper: PixelShiftOffset = PixelShiftOffset(),
    val foreground: PixelShiftOffset = PixelShiftOffset(),
)

internal fun resolveStandbyShiftOffsets(
    oledPixelShiftEnabled: Boolean,
    pixelShift: PixelShiftOffset,
): StandbyShiftOffsets = StandbyShiftOffsets(
    wallpaper = PixelShiftOffset(),
    foreground = if (oledPixelShiftEnabled) pixelShift else PixelShiftOffset(),
)

internal fun buildMediaFileCacheKey(file: File): String =
    "${file.absolutePath}:${file.lastModified()}:${file.length()}"

@Composable
fun StandbyScreen(
    uiState: QuickScreenUiState,
    mediaDir: File,
    modifier: Modifier = Modifier,
    onActiveWallpaperChanged: (String?) -> Unit = {},
) {
    val cfg = uiState.config
    val style = uiState.effectiveStyle
    var nowMillis by remember { mutableStateOf(System.currentTimeMillis()) }
    var activeWallpaperIdx by remember { mutableIntStateOf(0) }

    LaunchedEffect(Unit) {
        while (true) {
            nowMillis = System.currentTimeMillis()
            delay(1_000L)
        }
    }

    // Immediately clamp index on wallpaper deletion and drive slideshow rotation
    LaunchedEffect(cfg.wallpapers.items, cfg.wallpapers.intervalSec) {
        val count = cfg.wallpapers.items.size
        if (count == 0) {
            activeWallpaperIdx = 0
            return@LaunchedEffect
        }
        if (activeWallpaperIdx >= count) {
            activeWallpaperIdx = count - 1
        }
        if (count <= 1 || cfg.wallpapers.intervalSec <= 0) {
            return@LaunchedEffect
        }
        while (true) {
            delay(cfg.wallpapers.intervalSec * 1_000L)
            activeWallpaperIdx = (activeWallpaperIdx + 1) % count
        }
    }

    val safeIndex = if (cfg.wallpapers.items.isEmpty()) -1 else activeWallpaperIdx.coerceIn(0, cfg.wallpapers.items.lastIndex)
    val currentWallpaper = if (safeIndex >= 0) cfg.wallpapers.items[safeIndex] else null
    val hasCustomPoster = remember(cfg.wallpapers.items, mediaDir) {
        cfg.wallpapers.items.any { item ->
            !item.file.startsWith("builtin://") &&
                File(mediaDir, item.file.removePrefix("media/")).isFile
        }
    }

    LaunchedEffect(currentWallpaper?.file) {
        onActiveWallpaperChanged(currentWallpaper?.file)
    }

    val shift = resolveStandbyShiftOffsets(cfg.system.oledPixelShift, uiState.pixelShift).foreground
    val qrBottomClearance = if (uiState.isQrVisible) (style.qrSizeDp + 36).dp else 0.dp
    val rightFraction = (style.panelWidthPct / 100f).coerceIn(0.24f, 0.58f)
    val leftFraction = (1f - rightFraction).coerceIn(0.42f, 0.76f)

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(
                Brush.linearGradient(
                    listOf(Color(0xFF090E1A), Color(0xFF121C33), Color(0xFF0B1324)),
                ),
            ),
    ) {
        when (cfg.display.layout) {
            "immersive" -> {
                val bgAlpha = style.panelBgOpacityPct.coerceIn(0, 100) / 100f
                WallpaperSurface(
                    wallpaperFile = currentWallpaper?.file,
                    fitMode = cfg.wallpapers.fitMode,
                    mediaDir = mediaDir,
                    modifier = Modifier.fillMaxSize(),
                )
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(
                            Brush.horizontalGradient(
                                listOf(
                                    Color.Transparent,
                                    Color(0xFF090E1A).copy(alpha = 0.25f * bgAlpha),
                                    Color(0xFF090E1A).copy(alpha = 0.45f * bgAlpha),
                                ),
                            ),
                        ),
                )
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .offset(x = shift.xDp.dp, y = shift.yDp.dp),
                ) {
                    if (!hasCustomPoster) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.CenterStart)
                                .fillMaxWidth(leftFraction)
                                .fillMaxHeight()
                                .padding(start = 36.dp, top = 36.dp, end = 16.dp, bottom = 36.dp + qrBottomClearance),
                        ) {
                            EmptyPosterTwoStepGuide(
                                uiState = uiState,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }
                    }
                    Box(
                        modifier = Modifier
                            .align(Alignment.TopEnd)
                            .fillMaxWidth(rightFraction)
                            .fillMaxHeight()
                            .padding(
                                start = style.panelMarginLeftDp.dp,
                                top = style.panelMarginTopDp.dp,
                                end = style.panelMarginRightDp.dp,
                                bottom = style.panelMarginBottomDp.dp,
                            ),
                    ) {
                        BrandInfoPanel(
                            uiState = uiState,
                            style = style,
                            nowMillis = nowMillis,
                            mediaDir = mediaDir,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }
            }

            "guide" -> {
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .offset(x = shift.xDp.dp, y = shift.yDp.dp),
                ) {
                    CastGuideCard(
                        uiState = uiState,
                        modifier = Modifier
                            .weight(leftFraction)
                            .fillMaxHeight()
                            .padding(start = 36.dp, top = 36.dp, bottom = 36.dp + qrBottomClearance),
                    )
                    Box(
                        modifier = Modifier
                            .weight(rightFraction)
                            .fillMaxHeight()
                            .padding(
                                start = style.panelMarginLeftDp.dp,
                                top = style.panelMarginTopDp.dp,
                                end = style.panelMarginRightDp.dp,
                                bottom = style.panelMarginBottomDp.dp,
                            ),
                    ) {
                        BrandInfoPanel(
                            uiState = uiState,
                            style = style,
                            nowMillis = nowMillis,
                            mediaDir = mediaDir,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }
            }

            else -> {
                // Layout A: Classic Split (rounded poster card or 2-step empty-poster guide + configurable right brand/time panel)
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .offset(x = shift.xDp.dp, y = shift.yDp.dp),
                ) {
                    if (hasCustomPoster) {
                        WallpaperSurface(
                            wallpaperFile = currentWallpaper?.file,
                            fitMode = cfg.wallpapers.fitMode,
                            mediaDir = mediaDir,
                            modifier = Modifier
                                .weight(leftFraction)
                                .fillMaxHeight()
                                .padding(start = 36.dp, top = 36.dp, bottom = 36.dp)
                                .clip(RoundedCornerShape(24.dp)),
                        )
                    } else {
                        EmptyPosterTwoStepGuide(
                            uiState = uiState,
                            modifier = Modifier
                                .weight(leftFraction)
                                .fillMaxHeight()
                                .padding(start = 36.dp, top = 36.dp, bottom = 36.dp + qrBottomClearance),
                        )
                    }
                    Box(
                        modifier = Modifier
                            .weight(rightFraction)
                            .fillMaxHeight()
                            .padding(
                                start = style.panelMarginLeftDp.dp,
                                top = style.panelMarginTopDp.dp,
                                end = style.panelMarginRightDp.dp,
                                bottom = style.panelMarginBottomDp.dp,
                            ),
                    ) {
                        BrandInfoPanel(
                            uiState = uiState,
                            style = style,
                            nowMillis = nowMillis,
                            mediaDir = mediaDir,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }
            }
        }

        BottomLeftQrOverlay(
            lanIp = uiState.lanIp,
            webPort = uiState.webPort,
            visible = uiState.isQrVisible,
            qrSizeDp = style.qrSizeDp,
            showText = style.qrShowText,
            modifier = Modifier
                .align(Alignment.BottomStart)
                .offset(x = shift.xDp.dp, y = shift.yDp.dp),
        )
    }
}

@Composable
private fun BrandInfoPanel(
    uiState: QuickScreenUiState,
    style: EffectiveBrandStyle,
    nowMillis: Long,
    mediaDir: File,
    modifier: Modifier = Modifier,
) {
    val cfg = uiState.config
    val isCentered = style.infoAlign == "center"
    val horizontalAlign = if (isCentered) Alignment.CenterHorizontally else Alignment.Start
    val textAlign = if (isCentered) TextAlign.Center else TextAlign.Start

    val isLight = uiState.useLightCardTheme
    val bgAlpha = style.panelBgOpacityPct.coerceIn(0, 100) / 100f
    val cardBg = (if (isLight) Color(0xFFF8FAFC) else Color(0xFF0F172A)).copy(alpha = bgAlpha)
    val primaryText = if (isLight) Color(0xFF0F172A) else Color(0xFFF8FAFC)
    val secondaryText = if (isLight) Color(0xFF334155) else Color(0xFFCBD5E1)
    val accentText = if (isLight) Color(0xFF1D4ED8) else Color(0xFF93C5FD)
    // WCAG AA >= 4.5:1 PIN color on both light and dark surfaces (no low-contrast yellow on white!)
    val pinTextColor = if (isLight) Color(0xFFB45309) else Color(0xFFFCD34D)
    val pinBadgeBg = if (isLight) Color(0xFFFEF3C7) else Color(0x33FCD34D)

    val timePattern = if (cfg.display.clock24h) "HH:mm" else "hh:mm a"
    val timeStr = remember(nowMillis / 1000L, timePattern) {
        SimpleDateFormat(timePattern, Locale.getDefault()).format(Date(nowMillis))
    }
    val dateStr = remember(nowMillis / 60_000L) {
        SimpleDateFormat("yyyy年MM月dd日 · EEEE", Locale.CHINA).format(Date(nowMillis))
    }

    val pinToShow = uiState.session.activePin
        ?: if (cfg.security.castPinEnabled && cfg.security.castPinMode == "static") cfg.security.castPinStatic else null

    BoxWithConstraints(
        modifier = modifier
            .clip(RoundedCornerShape(24.dp))
            .background(cardBg),
    ) {
        // Adapt vertical rhythm & extreme typography cleanly so 160dp Logo + 64sp Title + 96sp Time + 48sp Room
        // never clip Room Name, Quick-Connect Code, PIN, or Version on 960x540dp TV canvases.
        val availH = maxHeight.value.coerceAtLeast(320f)
        val narrowPanel = maxWidth < 240.dp
        val logoFile = if (cfg.brand.logoVisible && !cfg.brand.logoFile.isNullOrBlank()) {
            File(mediaDir, cfg.brand.logoFile!!.removePrefix("media/")).takeIf { it.isFile }
        } else {
            null
        }
        val hasLogo = logoFile != null
        val hasCompany = cfg.brand.companyName.isNotBlank()
        val rawLogoH = if (hasLogo) style.logoHeightDp.toFloat() else 0f
        val rawTitleH = if (hasCompany) style.titleFontSizeSp * 1.45f else 0f
        val rawTimeH = style.timeFontSizeSp * 1.25f + if (cfg.display.showDate) style.dateFontSizeSp * 1.5f else 0f
        val rawRoomH = style.roomFontSizeSp * if (narrowPanel) 2.5f else 1.45f
        val rawNoticeH = if (cfg.display.welcomeNotice.isNotBlank()) 44f else 0f
        val reservedFooterH = 136f // 2-line connect code/IP + PIN + version + breathing room
        val estimatedTotal = rawLogoH + rawTitleH + rawTimeH + rawRoomH + rawNoticeH + reservedFooterH

        val compactFactor = if (estimatedTotal > availH - 36f) {
            ((availH - 36f - reservedFooterH).coerceAtLeast(160f) /
                (rawLogoH + rawTitleH + rawTimeH + rawRoomH + rawNoticeH).coerceAtLeast(1f)).coerceIn(0.48f, 1.0f)
        } else {
            1.0f
        }
        val tight = compactFactor < 0.85f
        val hPad = if (narrowPanel) 16.dp else 24.dp
        val vPad = if (tight) 14.dp else 22.dp
        val gapLarge = if (tight) 6.dp else 14.dp
        val gapSmall = if (tight) 4.dp else 8.dp

        val effLogoDp = (style.logoHeightDp * compactFactor).toInt().coerceIn(24, style.logoHeightDp)
        val effTitleSp = (style.titleFontSizeSp * compactFactor).toInt().coerceIn(18, style.titleFontSizeSp)
        val effTimeSp = (style.timeFontSizeSp * compactFactor).toInt().coerceIn(28, style.timeFontSizeSp)
        val effDateSp = (style.dateFontSizeSp * compactFactor).toInt().coerceIn(12, style.dateFontSizeSp)
        // Prioritize Room Name legibility: keep room font scale higher than brand/logo under pressure
        val effRoomSp = (style.roomFontSizeSp * (0.5f + 0.5f * compactFactor)).toInt().coerceIn(18, style.roomFontSizeSp)

        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = hPad, vertical = vPad),
            horizontalAlignment = horizontalAlign,
        ) {
            // 1. Company Logo
            if (logoFile != null) {
                val context = LocalContext.current
                val logoCacheKey = buildMediaFileCacheKey(logoFile)
                val logoRequest = remember(context, logoCacheKey) {
                    ImageRequest.Builder(context)
                        .data(logoFile)
                        .memoryCacheKey(logoCacheKey)
                        .diskCacheKey(logoCacheKey)
                        .build()
                }
                AsyncImage(
                    model = logoRequest,
                    contentDescription = "公司 Logo",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .height(effLogoDp.dp)
                        .fillMaxWidth(),
                    alignment = if (isCentered) Alignment.Center else Alignment.CenterStart,
                )
                Spacer(modifier = Modifier.height(gapLarge))
            }

            // 2. Company / Brand Name
            if (hasCompany) {
                Text(
                    text = cfg.brand.companyName,
                    color = primaryText,
                    fontSize = effTitleSp.sp,
                    lineHeight = (effTitleSp * 1.15f).sp,
                    fontWeight = FontWeight.Bold,
                    maxLines = if (tight) 1 else 2,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = textAlign,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(modifier = Modifier.height(gapLarge))
            }

            // 3. Current Time (tabular-nums) + optional Date
            Text(
                text = timeStr,
                color = primaryText,
                style = TextStyle(
                    fontSize = effTimeSp.sp,
                    lineHeight = (effTimeSp * 1.05f).sp,
                    fontWeight = FontWeight.SemiBold,
                    fontFeatureSettings = "tnum",
                    textAlign = textAlign,
                ),
                modifier = Modifier.fillMaxWidth(),
            )
            if (cfg.display.showDate) {
                Text(
                    text = dateStr,
                    color = secondaryText,
                    fontSize = effDateSp.sp,
                    textAlign = textAlign,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 2.dp),
                )
            }

            Spacer(modifier = Modifier.height(gapLarge))

            // 4. Current Room / Discovery Name (always protected from clipping)
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = if (isCentered) Arrangement.Center else Arrangement.Start,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Box(
                    modifier = Modifier
                        .size(effRoomSp.dp.coerceAtMost(40.dp))
                        .clip(RoundedCornerShape(6.dp))
                        .background(accentText.copy(alpha = 0.2f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = "TV",
                        color = accentText,
                        fontSize = (effRoomSp * 0.42f).coerceAtMost(18f).sp,
                        fontWeight = FontWeight.Bold,
                    )
                }
                Spacer(modifier = Modifier.width(10.dp))
                Text(
                    text = uiState.resolvedDiscoveryName,
                    color = primaryText,
                    fontSize = effRoomSp.sp,
                    lineHeight = (effRoomSp * 1.15f).sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = if (tight) 1 else 2,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = textAlign,
                )
            }

            Spacer(modifier = Modifier.height(gapSmall))

            // 5. Status & Guidance Block (Wi-Fi, Quick-Connect Code / IP:Port, Cast PIN, Audio Now Playing)
            if (cfg.display.showWifiHint && cfg.display.wifiSsid.isNotBlank() && !tight) {
                val wifiLine = if (cfg.display.wifiPassword.isNotBlank()) {
                    "Wi-Fi: ${cfg.display.wifiSsid}  ·  密码: ${cfg.display.wifiPassword}"
                } else {
                    "Wi-Fi: ${cfg.display.wifiSsid}"
                }
                Text(
                    text = wifiLine,
                    color = secondaryText,
                    fontSize = 13.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = textAlign,
                )
            }

            if (cfg.display.showQuickCode) {
                val targetLines = uiState.connectTargetLines
                if (targetLines != null) {
                    Column(
                        horizontalAlignment = horizontalAlign,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(top = 4.dp),
                    ) {
                        Text(
                            text = targetLines.primary,
                            color = accentText,
                            style = TextStyle(
                                fontSize = 15.sp,
                                fontWeight = FontWeight.Bold,
                                fontFeatureSettings = "tnum",
                                textAlign = textAlign,
                            ),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        if (!targetLines.secondary.isNullOrBlank()) {
                            Text(
                                text = targetLines.secondary,
                                color = secondaryText,
                                style = TextStyle(
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Medium,
                                    fontFeatureSettings = "tnum",
                                    textAlign = textAlign,
                                ),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(top = 2.dp),
                            )
                        }
                    }
                } else {
                    Text(
                        text = "未连接局域网 · 请检查网络",
                        color = if (isLight) Color(0xFFB91C1C) else Color(0xFFFCA5A5),
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        textAlign = textAlign,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(top = 4.dp),
                    )
                }
            }

            if (!pinToShow.isNullOrBlank()) {
                Box(
                    modifier = Modifier
                        .padding(top = 4.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(pinBadgeBg)
                        .padding(horizontal = 10.dp, vertical = 3.dp),
                ) {
                    Text(
                        text = "防误投 4 位 PIN: $pinToShow",
                        color = pinTextColor,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.Bold,
                        textAlign = textAlign,
                    )
                }
            }

            if (uiState.session.state == CastState.CASTING_AP_AUDIO && uiState.session.audioMetadata != null) {
                val meta = uiState.session.audioMetadata!!
                Column(
                    modifier = Modifier
                        .padding(top = 8.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(accentText.copy(alpha = 0.14f))
                        .padding(10.dp),
                    horizontalAlignment = horizontalAlign,
                ) {
                    Text(text = "♫ AirPlay 音频播放中", color = accentText, fontSize = 12.sp, fontWeight = FontWeight.Bold)
                    Text(
                        text = meta.title,
                        color = primaryText,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (meta.artist.isNotBlank()) {
                        Text(
                            text = meta.artist,
                            color = secondaryText,
                            fontSize = 13.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }

            if (cfg.display.welcomeNotice.isNotBlank() && !tight) {
                Text(
                    text = cfg.display.welcomeNotice,
                    color = secondaryText,
                    fontSize = 13.sp,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = textAlign,
                    modifier = Modifier.padding(top = 6.dp),
                )
            }

            if (!uiState.recoveryWarning.isNullOrBlank()) {
                Text(
                    text = uiState.recoveryWarning,
                    color = if (isLight) Color(0xFFB45309) else Color(0xFFFCD34D),
                    fontSize = 12.sp,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = textAlign,
                    modifier = Modifier.padding(top = 4.dp),
                )
            }

            Spacer(modifier = Modifier.weight(1f))

            // 6. Subtle Software Version & real engine readiness summary pinned to bottom
            val engineTag = buildString {
                append("QuickScreen v${uiState.appVersion}")
                if (uiState.airplayAvailability.listening) append(" · AirPlay")
                if (uiState.directListening) append(" · Direct:${uiState.directPort}")
            }
            Text(
                text = engineTag,
                color = secondaryText.copy(alpha = 0.72f),
                fontSize = 12.sp,
                lineHeight = 16.sp,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                textAlign = textAlign,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

@Composable
private fun WallpaperSurface(
    wallpaperFile: String?,
    fitMode: String,
    mediaDir: File,
    modifier: Modifier = Modifier,
) {
    val scale = if (fitMode == "contain") ContentScale.Fit else ContentScale.Crop
    val localFile = wallpaperFile
        ?.takeUnless { it.startsWith("builtin://") }
        ?.let { File(mediaDir, it.removePrefix("media/")) }
        ?.takeIf { it.isFile }

    if (localFile != null) {
        val context = LocalContext.current
        val wpCacheKey = buildMediaFileCacheKey(localFile)
        val wpRequest = remember(context, wpCacheKey) {
            ImageRequest.Builder(context)
                .data(localFile)
                .memoryCacheKey(wpCacheKey)
                .diskCacheKey(wpCacheKey)
                .build()
        }
        AsyncImage(
            model = wpRequest,
            contentDescription = "待机壁纸",
            contentScale = scale,
            modifier = modifier.background(Color.Black),
        )
    } else {
        Box(
            modifier = modifier.background(
                Brush.linearGradient(
                    listOf(Color(0xFF1E3A8A), Color(0xFF0F172A), Color(0xFF312E81)),
                ),
            ),
        )
    }
}

@Composable
private fun EmptyPosterTwoStepGuide(
    uiState: QuickScreenUiState,
    modifier: Modifier = Modifier,
) {
    val discoveryName = uiState.resolvedDiscoveryName
    val online = uiState.lanIp.isNotBlank()
    val codeDisplay = uiState.quickCode ?: if (online) "${uiState.lanIp}:${uiState.directPort}" else "等待网络连接"

    Column(
        modifier = modifier
            .clip(RoundedCornerShape(24.dp))
            .background(
                Brush.linearGradient(
                    listOf(Color(0xFF132247), Color(0xFF0F172A), Color(0xFF1E1B4B)),
                ),
            )
            .padding(28.dp),
        verticalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(
                text = "快速投屏指引",
                color = Color(0xFF93C5FD),
                fontSize = 15.sp,
                fontWeight = FontWeight.Bold,
            )
            Text(
                text = "连接到「$discoveryName」",
                color = Color.White,
                fontSize = 30.sp,
                fontWeight = FontWeight.Bold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }

        Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
            GuideStep(
                badge = "STEP 1 · 电脑 / 手机投屏（非扫码入口）",
                title = "① 电脑投屏：打开 QuickScreen 输入右侧快连码",
                detail = if (online) {
                    "当前快连码：$codeDisplay · iPhone / iPad 也可在控制中心「屏幕镜像」直接选择「$discoveryName」。"
                } else {
                    "请先将电视接入局域网，连网后将自动显示快连码与 AirPlay 发现名。"
                },
                highlightColor = Color(0xFF86EFAC),
            )
            GuideStep(
                badge = "STEP 2 · 大屏海报与运维管理",
                title = "② 管理员配置：手机扫左下角二维码",
                detail = if (online) {
                    "扫码或访问 http://${uiState.lanIp}:${uiState.webPort} 上传企业海报、修改房间名或管理投屏策略。"
                } else {
                    "连网后可扫描左下角配置二维码上传海报壁纸，上传后此处将自动轮播企业海报。"
                },
                highlightColor = Color(0xFFA5B4FC),
            )
        }

        Text(
            text = "按遥控器「菜单」或「确认」键可随时唤出大屏运维面板",
            color = Color(0xFF94A3B8),
            fontSize = 13.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun CastGuideCard(
    uiState: QuickScreenUiState,
    modifier: Modifier = Modifier,
) {
    val discoveryName = uiState.resolvedDiscoveryName
    val online = uiState.lanIp.isNotBlank()
    val airplayReady = online && uiState.airplayAvailability.listening
    val directReady = online && uiState.directListening

    Column(
        modifier = modifier
            .clip(RoundedCornerShape(24.dp))
            .background(Color(0xCC111A2E))
            .padding(28.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        // Prominent hero header emphasizing the exact room/discovery name to select
        Text(
            text = "投屏到「$discoveryName」",
            color = Color.White,
            fontSize = 30.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )

        if (!online) {
            GuideStep(
                badge = "网络离线",
                title = "请先检查电视网络连接",
                detail = "连接同一局域网后，AirPlay 与 macOS 桌面投屏将自动就绪。",
                highlightColor = Color(0xFFFCA5A5),
            )
        } else {
            val airplayDetail = when {
                airplayReady && uiState.airplayAvailability.mdnsPublished ->
                    "控制中心 → 屏幕镜像中选择「$discoveryName」即可镜像或视频直投。"
                airplayReady ->
                    "AirPlay 监听中 (端口 ${uiState.airplayAvailability.listeningPort})，正在广播「$discoveryName」…"
                else ->
                    "AirPlay 引擎当前未就绪，请检查服务状态或重启应用。"
            }
            GuideStep(
                badge = if (airplayReady) "iPhone / iPad · AirPlay 就绪" else "iPhone / iPad · AirPlay 未就绪",
                title = "屏幕镜像中选择「$discoveryName」",
                detail = airplayDetail,
                highlightColor = if (airplayReady) Color(0xFF93C5FD) else Color(0xFFFCD34D),
            )

            val macDetail = if (directReady) {
                "打开 macOS 版 QuickScreen 客户端，选择「$discoveryName」即可 1080p60 镜像、无线扩展副屏或单窗口共享。"
            } else {
                "QuickScreen Direct 引擎未启动，请稍候或检查端口冲突。"
            }
            GuideStep(
                badge = if (directReady) "macOS · QuickScreen Direct 就绪" else "macOS · Direct 未就绪",
                title = "一键镜像 / 扩展副屏 / 单窗口共享",
                detail = macDetail,
                highlightColor = if (directReady) Color(0xFF86EFAC) else Color(0xFFFCD34D),
            )

            val codeLine = if (!uiState.quickCode.isNullOrBlank()) {
                "电脑快连码：${uiState.quickCode}   ·   直连地址：${uiState.lanIp}:${uiState.directPort}"
            } else {
                "直连地址：${uiState.lanIp}:${uiState.directPort}（手动输入地址连接）"
            }
            GuideStep(
                badge = "手动定位连接（无需组播发现）",
                title = if (!uiState.quickCode.isNullOrBlank()) "电脑快连码 ${uiState.quickCode}" else "直连地址 ${uiState.lanIp}:${uiState.directPort}",
                detail = "$codeLine · 管理员请扫左下角二维码配置大屏。",
                highlightColor = Color(0xFFA5B4FC),
            )
        }
    }
}

@Composable
private fun GuideStep(
    badge: String,
    title: String,
    detail: String,
    highlightColor: Color = Color(0xFF93C5FD),
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(16.dp))
            .background(Color(0x28FFFFFF))
            .padding(horizontal = 16.dp, vertical = 12.dp),
    ) {
        Text(text = badge, color = highlightColor, fontSize = 12.sp, fontWeight = FontWeight.Bold)
        Text(
            text = title,
            color = Color.White,
            fontSize = 18.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Text(
            text = detail,
            color = Color(0xFFCBD5E1),
            fontSize = 13.sp,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
