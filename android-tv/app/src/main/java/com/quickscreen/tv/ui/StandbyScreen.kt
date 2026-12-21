package com.quickscreen.tv.ui

import android.graphics.BitmapFactory
import android.os.Build
import android.util.Log
import android.media.ExifInterface
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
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
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.Coil
import coil.compose.AsyncImage
import coil.request.CachePolicy
import coil.request.ImageRequest
import coil.size.Precision
import coil.size.Scale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.cos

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

internal const val WALLPAPER_CROSSFADE_DURATION_MS = 1_200

internal data class WallpaperLayerAlphas(
    val outgoingAlpha: Float,
    val incomingAlpha: Float,
)

/**
 * Computes outgoing & incoming layer alphas for a smooth wallpaper crossfade.
 * - In `contain` mode (or gradient fallback): linear dissolve (`1 - p` / `p`) so non-overlapping
 *   letterbox edges fade evenly without snapping.
 * - In `cover` full-bleed mode: cubic hold-out (`1 - p^3` / `p`) so the outgoing image stays near
 *   opaque underneath while the incoming image fades over it, eliminating the 25% midpoint dark dip.
 */
internal fun computeWallpaperCrossfadeAlphas(
    progress: Float,
    fitMode: String,
    incomingIsFullBleedImage: Boolean = true,
): WallpaperLayerAlphas {
    val p = progress.coerceIn(0f, 1f)
    val useLinear = fitMode == "contain" || !incomingIsFullBleedImage
    val outgoing = if (useLinear) 1f - p else 1f - p * p * p
    return WallpaperLayerAlphas(
        outgoingAlpha = outgoing.coerceIn(0f, 1f),
        incomingAlpha = p,
    )
}

internal data class WallpaperSlideSpec(
    val slideKey: String,
    val wallpaperFile: String?,
    val localFile: File?,
)

internal fun resolveWallpaperSlideSpec(
    wallpaperFile: String?,
    mediaDir: File,
): WallpaperSlideSpec {
    val localFile = wallpaperFile
        ?.takeUnless { it.startsWith("builtin://") }
        ?.let { File(mediaDir, it.removePrefix("media/")) }
        ?.takeIf { it.isFile }
    val slideKey = localFile?.let(::buildMediaFileCacheKey)
        ?: "builtin:${wallpaperFile.orEmpty()}"
    return WallpaperSlideSpec(
        slideKey = slideKey,
        wallpaperFile = wallpaperFile,
        localFile = localFile,
    )
}

internal data class WallpaperCrossfadeState(
    val active: WallpaperSlideSpec,
    val outgoing: WallpaperSlideSpec? = null,
    val pending: WallpaperSlideSpec? = null,
    val fadeGen: Int = 0,
)

/**
 * Pure transition reducer when the desired wallpaper target changes.
 * Returns `(nextState, startFadeImmediately)`.
 * - If [nextTarget] matches the currently active slide (and nothing else is pending): no-op.
 * - If [nextTarget] is a built-in gradient (`localFile == null`) or is already mounted as `outgoing`,
 *   starts the crossfade immediately without waiting for disk decode.
 * - Otherwise stages [nextTarget] in `pending` at `alpha = 0f` until Coil decodes it (zero black flash).
 */
internal fun reduceWallpaperTargetChanged(
    state: WallpaperCrossfadeState,
    nextTarget: WallpaperSlideSpec,
): Pair<WallpaperCrossfadeState, Boolean> {
    if (nextTarget.slideKey == state.active.slideKey) {
        return if (state.pending != null) {
            state.copy(pending = null) to false
        } else {
            state to false
        }
    }
    if (state.pending?.slideKey == nextTarget.slideKey) {
        return state to false
    }
    val canStartImmediately = nextTarget.localFile == null ||
        state.outgoing?.slideKey == nextTarget.slideKey
    return if (canStartImmediately) {
        WallpaperCrossfadeState(
            active = nextTarget,
            outgoing = state.active,
            pending = null,
            fadeGen = state.fadeGen + 1,
        ) to true
    } else {
        state.copy(pending = nextTarget) to false
    }
}

/**
 * Promotes a decoded `pending` slide into `active` and moves the previous `active` slide into `outgoing`,
 * triggering a crossfade animation.
 */
internal fun reduceWallpaperDecodeFinished(
    state: WallpaperCrossfadeState,
    readyKey: String,
    success: Boolean = true,
): Pair<WallpaperCrossfadeState, Boolean> {
    val pending = state.pending ?: return state to false
    if (pending.slideKey != readyKey) return state to false
    if (!success) return state.copy(pending = null) to false
    return WallpaperCrossfadeState(
        active = pending,
        outgoing = state.active,
        pending = null,
        fadeGen = state.fadeGen + 1,
    ) to true
}

/**
 * Clears `outgoing` once the matching crossfade generation completes.
 */
internal fun reduceWallpaperFadeFinished(
    state: WallpaperCrossfadeState,
    completedFadeGen: Int,
): WallpaperCrossfadeState {
    if (state.fadeGen != completedFadeGen || state.outgoing == null) {
        return state
    }
    return state.copy(outgoing = null)
}

internal enum class WallpaperMotionAxis {
    STATIC,
    PAN_VERTICAL,
    PAN_HORIZONTAL,
    ZOOM_BREATHE,
}

internal data class WallpaperMotionFrame(
    val axis: WallpaperMotionAxis,
    val surfaceWidthPx: Float,
    val surfaceHeightPx: Float,
    val scale: Float,
    val translationXPx: Float,
    val translationYPx: Float,
)

internal data class ImageQuadBounds(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
)

internal fun computeContainRenderedImageBounds(
    viewportWidthPx: Float,
    viewportHeightPx: Float,
    imageWidthPx: Int,
    imageHeightPx: Int,
    frame: WallpaperMotionFrame,
): ImageQuadBounds {
    val safeW = viewportWidthPx.coerceAtLeast(0f)
    val safeH = viewportHeightPx.coerceAtLeast(0f)
    if (safeW <= 0f || safeH <= 0f || imageWidthPx <= 0 || imageHeightPx <= 0) {
        return ImageQuadBounds(0f, 0f, safeW, safeH)
    }
    val fitScale = minOf(safeW / imageWidthPx.toFloat(), safeH / imageHeightPx.toFloat())
    val fittedW = imageWidthPx * fitScale
    val fittedH = imageHeightPx * fitScale
    val scaledW = fittedW * frame.scale
    val scaledH = fittedH * frame.scale
    val centerX = safeW / 2f + frame.translationXPx
    val centerY = safeH / 2f + frame.translationYPx
    return ImageQuadBounds(
        left = centerX - scaledW / 2f,
        top = centerY - scaledH / 2f,
        right = centerX + scaledW / 2f,
        bottom = centerY + scaledH / 2f,
    )
}

internal fun classifyWallpaperMotionAxis(
    dynamicMotionEnabled: Boolean,
    viewportWidthPx: Float,
    viewportHeightPx: Float,
    imageWidthPx: Int,
    imageHeightPx: Int,
    aspectTolerance: Float = 0.06f,
): WallpaperMotionAxis {
    if (!dynamicMotionEnabled) return WallpaperMotionAxis.STATIC
    if (viewportWidthPx <= 0f || viewportHeightPx <= 0f || imageWidthPx <= 0 || imageHeightPx <= 0) {
        return WallpaperMotionAxis.ZOOM_BREATHE
    }
    val viewportAspect = viewportWidthPx / viewportHeightPx
    val imageAspect = imageWidthPx.toFloat() / imageHeightPx.toFloat()
    val ratio = imageAspect / viewportAspect
    return when {
        ratio < 1f - aspectTolerance -> WallpaperMotionAxis.PAN_VERTICAL
        ratio > 1f + aspectTolerance -> WallpaperMotionAxis.PAN_HORIZONTAL
        else -> WallpaperMotionAxis.ZOOM_BREATHE
    }
}

internal fun computeWallpaperMotionFrame(
    dynamicMotionEnabled: Boolean,
    fitMode: String,
    viewportWidthPx: Float,
    viewportHeightPx: Float,
    imageWidthPx: Int,
    imageHeightPx: Int,
    phase: Float,
    invertDirection: Boolean = false,
    aspectTolerance: Float = 0.06f,
): WallpaperMotionFrame {
    val axis = classifyWallpaperMotionAxis(
        dynamicMotionEnabled = dynamicMotionEnabled,
        viewportWidthPx = viewportWidthPx,
        viewportHeightPx = viewportHeightPx,
        imageWidthPx = imageWidthPx,
        imageHeightPx = imageHeightPx,
        aspectTolerance = aspectTolerance,
    )
    val p = phase.coerceIn(0f, 1f)
    val ep = if (invertDirection) 1f - p else p
    val signedWave = (-cos(Math.PI * ep)).toFloat()
    val zoomProgress = (0.5 * (1.0 - cos(Math.PI * ep))).toFloat()

    val isContain = fitMode == "contain"
    val safeViewportW = viewportWidthPx.coerceAtLeast(0f)
    val safeViewportH = viewportHeightPx.coerceAtLeast(0f)
    val surfaceW: Float
    val surfaceH: Float
    if (!isContain && imageWidthPx > 0 && imageHeightPx > 0 && safeViewportW > 0f && safeViewportH > 0f) {
        val coverScale = maxOf(safeViewportW / imageWidthPx.toFloat(), safeViewportH / imageHeightPx.toFloat())
        surfaceW = imageWidthPx * coverScale
        surfaceH = imageHeightPx * coverScale
    } else {
        surfaceW = safeViewportW
        surfaceH = safeViewportH
    }

    val scale: Float
    val tx: Float
    val ty: Float
    if (isContain) {
        if (
            imageWidthPx <= 0 ||
            imageHeightPx <= 0 ||
            safeViewportW <= 0f ||
            safeViewportH <= 0f ||
            axis == WallpaperMotionAxis.STATIC
        ) {
            scale = 1f
            tx = 0f
            ty = 0f
        } else {
            val fitScale = minOf(safeViewportW / imageWidthPx.toFloat(), safeViewportH / imageHeightPx.toFloat())
            val fittedW = imageWidthPx * fitScale
            val fittedH = imageHeightPx * fitScale
            when (axis) {
                WallpaperMotionAxis.PAN_VERTICAL -> {
                    scale = 0.94f
                    val maxSafeTy = maxOf(0f, (safeViewportH - fittedH * scale) / 2f)
                    tx = 0f
                    ty = signedWave * (maxSafeTy * 0.92f)
                }
                WallpaperMotionAxis.PAN_HORIZONTAL -> {
                    scale = 0.94f
                    val maxSafeTx = maxOf(0f, (safeViewportW - fittedW * scale) / 2f)
                    tx = signedWave * (maxSafeTx * 0.92f)
                    ty = 0f
                }
                WallpaperMotionAxis.ZOOM_BREATHE -> {
                    scale = 1.00f - 0.06f * zoomProgress
                    tx = 0f
                    ty = 0f
                }
                WallpaperMotionAxis.STATIC -> {
                    scale = 1f
                    tx = 0f
                    ty = 0f
                }
            }
        }
    } else {
        when (axis) {
            WallpaperMotionAxis.STATIC -> {
                scale = 1f
                tx = 0f
                ty = 0f
            }
            WallpaperMotionAxis.PAN_VERTICAL -> {
                scale = 1.04f
                val maxSafeTy = maxOf(0f, (surfaceH * scale - safeViewportH) / 2f)
                val ampTy = minOf(maxSafeTy * 0.94f, safeViewportH * 0.42f)
                tx = 0f
                ty = signedWave * ampTy
            }
            WallpaperMotionAxis.PAN_HORIZONTAL -> {
                scale = 1.04f
                val maxSafeTx = maxOf(0f, (surfaceW * scale - safeViewportW) / 2f)
                val ampTx = minOf(maxSafeTx * 0.94f, safeViewportW * 0.42f)
                tx = signedWave * ampTx
                ty = 0f
            }
            WallpaperMotionAxis.ZOOM_BREATHE -> {
                scale = 1.00f + 0.12f * zoomProgress
                tx = 0f
                ty = 0f
            }
        }
    }

    return WallpaperMotionFrame(
        axis = axis,
        surfaceWidthPx = surfaceW,
        surfaceHeightPx = surfaceH,
        scale = scale,
        translationXPx = tx,
        translationYPx = ty,
    )
}

internal fun isJpegHeader(file: File): Boolean = runCatching {
    FileInputStream(file).use { input ->
        input.read() == 0xFF && input.read() == 0xD8 && input.read() == 0xFF
    }
}.getOrDefault(false)

private fun decodeRawImageBounds(file: File): Pair<Int, Int>? {
    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.absolutePath, opts)
    val rawW = opts.outWidth
    val rawH = opts.outHeight
    return if (rawW > 0 && rawH > 0) rawW to rawH else null
}

internal fun decodeOrientedImageBounds(
    file: File,
    boundsReader: (File) -> Pair<Int, Int>? = ::decodeRawImageBounds,
    exifOrientationReader: (File) -> Int = { f ->
        ExifInterface(f.absolutePath).getAttributeInt(
            ExifInterface.TAG_ORIENTATION,
            ExifInterface.ORIENTATION_NORMAL,
        )
    },
): Pair<Int, Int>? = runCatching {
    val (rawW, rawH) = boundsReader(file) ?: return@runCatching null
    if (rawW <= 0 || rawH <= 0) return@runCatching null
    val orientation = if (isJpegHeader(file)) {
        runCatching { exifOrientationReader(file) }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
    } else {
        ExifInterface.ORIENTATION_NORMAL
    }
    when (orientation) {
        ExifInterface.ORIENTATION_ROTATE_90,
        ExifInterface.ORIENTATION_ROTATE_270,
        ExifInterface.ORIENTATION_TRANSPOSE,
        ExifInterface.ORIENTATION_TRANSVERSE,
        -> rawH to rawW
        else -> rawW to rawH
    }
}.getOrNull()

internal fun wallpaperIndex(current: Int, count: Int, intervalSec: Int): Int = when {
    count <= 0 -> -1
    intervalSec <= 0 -> 0
    else -> current.coerceIn(0, count - 1)
}

internal fun wallpaperRequest(
    context: android.content.Context,
    file: File,
    key: String,
    uhd: Boolean,
): ImageRequest = ImageRequest.Builder(context)
    .data(file)
    .size(if (uhd) 3840 else 1920, if (uhd) 2160 else 1080)
    .scale(Scale.FIT)
    .precision(Precision.INEXACT)
    .apply {
        // Pre-O has a small combined bitmap budget. The active and fading painters
        // own their images until the fade finishes; do not pin old slides too.
        if (uhd && Build.VERSION.SDK_INT < 26) memoryCachePolicy(CachePolicy.DISABLED)
    }
    .memoryCacheKey(if (uhd) "uhd:$key" else "hd:$key")
    .diskCacheKey(key)
    .build()

@Composable
fun StandbyScreen(
    uiState: QuickScreenUiState,
    mediaDir: File,
    wallpaperDir: File = mediaDir,
    modifier: Modifier = Modifier,
    uhd: Boolean = false,
    onWallpaperDecoded: (Pair<Int, Int>?) -> Unit = {},
    onActiveWallpaperChanged: (String?) -> Unit = {},
) {
    val cfg = uiState.config
    val wallpaperGl = LocalWallpaperGl.current
    val style = uiState.effectiveStyle
    var nowMillis by remember { mutableStateOf(System.currentTimeMillis()) }
    var activeWallpaperIdx by remember { mutableIntStateOf(0) }

    LaunchedEffect(Unit) {
        while (true) {
            nowMillis = System.currentTimeMillis()
            delay(1_000L)
        }
    }

    val count = cfg.wallpapers.items.size
    val interval = cfg.wallpapers.intervalSec
    val safeIndex = wallpaperIndex(activeWallpaperIdx, count, interval)
    LaunchedEffect(cfg.wallpapers.items, interval) {
        activeWallpaperIdx = safeIndex.coerceAtLeast(0)
        if (count <= 1 || interval <= 0) return@LaunchedEffect
        while (true) {
            delay(interval * 1_000L)
            activeWallpaperIdx = (activeWallpaperIdx + 1) % count
        }
    }

    val currentWallpaper = if (safeIndex >= 0) cfg.wallpapers.items[safeIndex] else null
    val hasCustomPoster = remember(cfg.wallpapers.items, wallpaperDir) {
        cfg.wallpapers.items.any { item ->
            !item.file.startsWith("builtin://") &&
                File(wallpaperDir, item.file.removePrefix("media/")).isFile
        }
    }

    LaunchedEffect(currentWallpaper?.file) {
        onActiveWallpaperChanged(currentWallpaper?.file)
    }

    // Preload the next scheduled wallpaper into Coil memory cache so slideshow crossfades start instantly.
    val preloadContext = LocalContext.current
    LaunchedEffect(safeIndex, cfg.wallpapers.items, interval, wallpaperDir, uhd, cfg.display.layout, wallpaperGl) {
        if (wallpaperGl != null) return@LaunchedEffect
        val items = cfg.wallpapers.items
        // A third UHD bitmap during a crossfade can exhaust the pre-O Java heap.
        if (uhd && Build.VERSION.SDK_INT < 26) return@LaunchedEffect
        if (interval > 0 && items.size > 1 && safeIndex >= 0 && cfg.display.layout != "guide") {
            val nextFile = items[(safeIndex + 1) % items.size].file
            val nextSpec = resolveWallpaperSlideSpec(nextFile, wallpaperDir)
            if (nextSpec.localFile != null) {
                val preloadReq = wallpaperRequest(preloadContext, nextSpec.localFile, nextSpec.slideKey, uhd)
                Coil.imageLoader(preloadContext).execute(preloadReq)
            }
        }
    }

    val shift = resolveStandbyShiftOffsets(cfg.system.oledPixelShift, uiState.pixelShift).foreground
    val qrBottomClearance = if (uiState.isQrVisible) (style.qrSizeDp + 36).dp else 0.dp
    val rightFraction = (style.panelWidthPct / 100f).coerceIn(0.24f, 0.58f)
    val leftFraction = (1f - rightFraction).coerceIn(0.42f, 0.76f)

    // Immersive wallpaper already paints an opaque backdrop, including while loading.
    val background = if (cfg.display.layout == "immersive") Modifier else Modifier.background(
        Brush.linearGradient(listOf(Color(0xFF090E1A), Color(0xFF121C33), Color(0xFF0B1324))),
    )
    Box(modifier = modifier.fillMaxSize().then(background)) {
        when (cfg.display.layout) {
            "immersive" -> {
                val bgAlpha = style.panelBgOpacityPct.coerceIn(0, 100) / 100f
                if (wallpaperGl != null) {
                    wallpaperGl.Load(resolveWallpaperSlideSpec(currentWallpaper?.file, wallpaperDir),
                        currentWallpaper?.hdrHeadroom ?: 1f, onWallpaperDecoded)
                } else WallpaperSurface(
                    wallpaperFile = currentWallpaper?.file,
                    fitMode = cfg.wallpapers.fitMode,
                    mediaDir = wallpaperDir,
                    uhd = uhd,
                    onWallpaperDecoded = onWallpaperDecoded,
                    dynamicMotion = cfg.wallpapers.dynamicMotion,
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
                            mediaDir = wallpaperDir,
                            uhd = uhd,
                            onWallpaperDecoded = onWallpaperDecoded,
                            dynamicMotion = cfg.wallpapers.dynamicMotion,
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

    val pinToShow = uiState.activePin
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
        val reservedFooterH = 158f // 2-line connect code/IP + PIN + display/network + version + breathing room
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

            // 5. Status & Guidance Block (Wi-Fi, Quick-Connect Code / IP:Port, Cast PIN)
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

            // 6. Subtle Display/Network & Software Version summary pinned to bottom
            Text(
                text = uiState.displayAndNetworkSummary,
                color = secondaryText.copy(alpha = 0.86f),
                style = TextStyle(
                    fontSize = 12.sp,
                    lineHeight = 16.sp,
                    fontWeight = FontWeight.Medium,
                    fontFeatureSettings = "tnum",
                    textAlign = textAlign,
                ),
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = 3.dp),
            )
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
internal fun WallpaperLayers(
    state: WallpaperCrossfadeState,
    content: @Composable (WallpaperSlideSpec) -> Unit,
) {
    // Keys are scoped to one call site. Changing roles must not recreate the painter,
    // image bounds or running pan/zoom animation while the slide is still visible.
    for (slide in listOfNotNull(state.outgoing, state.active, state.pending)) {
        key(slide.slideKey) { content(slide) }
    }
}

@Composable
private fun WallpaperSurface(
    wallpaperFile: String?,
    fitMode: String,
    mediaDir: File,
    uhd: Boolean,
    onWallpaperDecoded: (Pair<Int, Int>?) -> Unit,
    modifier: Modifier = Modifier,
    dynamicMotion: Boolean = true,
) {
    DisposableEffect(Unit) {
        onDispose { onWallpaperDecoded(null) }
    }
    val targetSpec = resolveWallpaperSlideSpec(wallpaperFile, mediaDir)
    var crossfadeState by remember { mutableStateOf(WallpaperCrossfadeState(active = targetSpec)) }
    val fadeProgress = remember { Animatable(1f) }
    var activeAnimGen by remember { mutableIntStateOf(0) }

    LaunchedEffect(targetSpec.slideKey) {
        val (nextState, _) = reduceWallpaperTargetChanged(crossfadeState, targetSpec)
        crossfadeState = nextState
    }

    // Only a successful decode can replace the current image. The slideshow timer
    // keeps advancing independently, so a hung request is superseded at the next tick.
    LaunchedEffect(crossfadeState.fadeGen) {
        val gen = crossfadeState.fadeGen
        if (gen > 0 && crossfadeState.outgoing != null) {
            fadeProgress.snapTo(0f)
            activeAnimGen = gen
            fadeProgress.animateTo(
                targetValue = 1f,
                animationSpec = tween(
                    durationMillis = WALLPAPER_CROSSFADE_DURATION_MS,
                    easing = FastOutSlowInEasing,
                ),
            )
            crossfadeState = reduceWallpaperFadeFinished(crossfadeState, gen)
        }
    }

    BoxWithConstraints(
        modifier = modifier
            .clipToBounds()
            .background(Color.Black),
        contentAlignment = Alignment.Center,
    ) {
        val density = LocalDensity.current
        val viewportWidthPx = with(density) { maxWidth.toPx() }
        val viewportHeightPx = with(density) { maxHeight.toPx() }

        val state = crossfadeState
        WallpaperLayers(state) { slide ->
            WallpaperSlideLayer(
                spec = slide,
                uhd = uhd,
                fitMode = fitMode,
                dynamicMotion = dynamicMotion,
                viewportWidthPx = viewportWidthPx,
                viewportHeightPx = viewportHeightPx,
                layerAlpha = {
                    when {
                        slide == state.pending -> 0f
                        state.outgoing == null -> 1f
                        else -> {
                            val alphas = computeWallpaperCrossfadeAlphas(
                                progress = if (activeAnimGen == state.fadeGen) fadeProgress.value else 0f,
                                fitMode = fitMode,
                                incomingIsFullBleedImage = state.active.localFile != null,
                            )
                            if (slide == state.outgoing) alphas.outgoingAlpha else alphas.incomingAlpha
                        }
                    }
                },
                active = slide == state.active,
                onWallpaperDecoded = onWallpaperDecoded,
                onDecodeFinished = { success ->
                    crossfadeState = reduceWallpaperDecodeFinished(crossfadeState, slide.slideKey, success).first
                },
            )
        }
    }
}

@Composable
private fun WallpaperSlideLayer(
    spec: WallpaperSlideSpec,
    uhd: Boolean,
    fitMode: String,
    dynamicMotion: Boolean,
    viewportWidthPx: Float,
    viewportHeightPx: Float,
    layerAlpha: () -> Float,
    active: Boolean,
    onWallpaperDecoded: (Pair<Int, Int>?) -> Unit,
    onDecodeFinished: (Boolean) -> Unit,
) {
    val contentScale = if (fitMode == "contain") ContentScale.Fit else ContentScale.Crop
    val localFile = spec.localFile
    val density = LocalDensity.current

    val motionPhaseState = if (dynamicMotion) {
        val infiniteTransition = rememberInfiniteTransition(label = "wallpaperMotion")
        infiniteTransition.animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 18_000, easing = LinearEasing),
                repeatMode = RepeatMode.Reverse,
            ),
            label = "wallpaperMotionPhase",
        )
    } else {
        null
    }

    val invertDirection = ((spec.wallpaperFile?.hashCode() ?: 0) and 1) != 0

    var loadedBounds by remember(spec.slideKey, uhd) { mutableStateOf<Pair<Int, Int>?>(null) }
    LaunchedEffect(active, loadedBounds) {
        if (active) onWallpaperDecoded(loadedBounds)
    }
    if (localFile != null) {
        val context = LocalContext.current
        val wpCacheKey = spec.slideKey
        var headerBounds by remember(wpCacheKey) { mutableStateOf<Pair<Int, Int>?>(null) }
        LaunchedEffect(wpCacheKey) {
            headerBounds = withContext(Dispatchers.IO) { decodeOrientedImageBounds(localFile) }
        }
        val imageBounds = headerBounds ?: loadedBounds
        val imgW = imageBounds?.first ?: 0
        val imgH = imageBounds?.second ?: 0

        val baseFrame = computeWallpaperMotionFrame(
            dynamicMotionEnabled = dynamicMotion,
            fitMode = fitMode,
            viewportWidthPx = viewportWidthPx,
            viewportHeightPx = viewportHeightPx,
            imageWidthPx = imgW,
            imageHeightPx = imgH,
            phase = 0f,
        )
        val surfaceModifier = if (baseFrame.surfaceWidthPx > 0f && baseFrame.surfaceHeightPx > 0f) {
            val surfaceWidthDp = with(density) { baseFrame.surfaceWidthPx.toDp() }
            val surfaceHeightDp = with(density) { baseFrame.surfaceHeightPx.toDp() }
            Modifier.requiredSize(surfaceWidthDp, surfaceHeightDp)
        } else {
            Modifier.fillMaxSize()
        }

        var requestUhd by remember(wpCacheKey, uhd) { mutableStateOf(uhd) }
        val wpRequest = remember(context, wpCacheKey, requestUhd) {
            wallpaperRequest(context, localFile, wpCacheKey, requestUhd)
        }
        AsyncImage(
            model = wpRequest,
            contentDescription = "待机壁纸",
            contentScale = contentScale,
            onSuccess = { state ->
                val drawable = state.result.drawable
                val bitmap = (drawable as? android.graphics.drawable.BitmapDrawable)?.bitmap
                val w = bitmap?.width ?: drawable.intrinsicWidth
                val h = bitmap?.height ?: drawable.intrinsicHeight
                if (w > 0 && h > 0) {
                    loadedBounds = w to h
                }
                onDecodeFinished(true)
            },
            onError = {
                if (requestUhd) {
                    Log.w("QuickScreenDisplay", "Retrying wallpaper at HD")
                    requestUhd = false
                } else {
                    onDecodeFinished(false)
                }
            },
            modifier = surfaceModifier.graphicsLayer {
                // A slide is one bitmap. Apply alpha to that draw instead of allocating
                // another full-size translucent render target during every crossfade.
                compositingStrategy = CompositingStrategy.ModulateAlpha
                val phase = motionPhaseState?.value ?: 0f
                val frame = computeWallpaperMotionFrame(
                    dynamicMotionEnabled = dynamicMotion,
                    fitMode = fitMode,
                    viewportWidthPx = viewportWidthPx,
                    viewportHeightPx = viewportHeightPx,
                    imageWidthPx = imgW,
                    imageHeightPx = imgH,
                    phase = phase,
                    invertDirection = invertDirection,
                )
                alpha = layerAlpha().coerceIn(0f, 1f)
                scaleX = frame.scale
                scaleY = frame.scale
                translationX = frame.translationXPx
                translationY = frame.translationYPx
            },
        )
    } else {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer {
                    alpha = layerAlpha().coerceIn(0f, 1f)
                    if (dynamicMotion) {
                        val phase = motionPhaseState?.value ?: 0f
                        val frame = computeWallpaperMotionFrame(
                            dynamicMotionEnabled = true,
                            fitMode = fitMode,
                            viewportWidthPx = viewportWidthPx,
                            viewportHeightPx = viewportHeightPx,
                            imageWidthPx = 0,
                            imageHeightPx = 0,
                            phase = phase,
                        )
                        scaleX = frame.scale
                        scaleY = frame.scale
                        translationX = frame.translationXPx
                        translationY = frame.translationYPx
                    } else {
                        scaleX = 1f
                        scaleY = 1f
                        translationX = 0f
                        translationY = 0f
                    }
                }
                .background(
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
