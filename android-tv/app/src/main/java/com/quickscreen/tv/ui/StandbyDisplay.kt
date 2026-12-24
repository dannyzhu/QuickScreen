package com.quickscreen.tv.ui

import android.app.ActivityManager
import android.app.Presentation
import android.graphics.Canvas
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.os.Build
import android.util.Log
import android.view.SurfaceControlViewHost
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewTreeObserver
import android.view.Window
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.annotation.RequiresApi
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCompositionContext
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner

internal enum class StandbyRenderer { WINDOW, EMBEDDED, DIRECT, PRESENTATION }

internal fun standbyFallback(renderer: StandbyRenderer): StandbyRenderer = when (renderer) {
    StandbyRenderer.DIRECT -> StandbyRenderer.PRESENTATION
    else -> StandbyRenderer.WINDOW
}

internal data class StandbyPlan(val decodeUhd: Boolean, val renderer: StandbyRenderer)

internal fun standbyPlan(
    width: Int, height: Int, outputWidth: Int, outputHeight: Int,
    enabled: Boolean, lowRam: Boolean, heapMb: Int, sdk: Int,
): StandbyPlan {
    // Pre-O bitmaps count against the Java heap. Leave room for both sides of a fade.
    val decode = enabled && !lowRam && (sdk >= 26 || heapMb >= 160) &&
        outputWidth >= 3840 && outputHeight >= 2160
    val renderer = when {
        !decode || width != 1920 || height != 1080 || outputWidth != 3840 || outputHeight != 2160 ->
            StandbyRenderer.WINDOW
        sdk >= 34 -> StandbyRenderer.EMBEDDED
        else -> StandbyRenderer.DIRECT
    }
    return StandbyPlan(decode, renderer)
}

@Composable
internal fun StandbyDisplay(
    activity: ComponentActivity,
    uiState: QuickScreenUiState,
    onGlChanged: (Boolean) -> Unit,
    onUhdChanged: (Boolean) -> Unit,
    onHdrChanged: (String?) -> Unit,
    content: @Composable (uhd: Boolean) -> Unit,
) {
    val manager = remember(activity) { activity.getSystemService(ActivityManager::class.java) }
    val lowRam = remember(manager) { manager?.isLowRamDevice != false }
    val gles = remember(manager) { manager?.deviceConfigurationInfo?.reqGlEsVersion ?: 0 }
    val heapMb = remember(manager) { manager?.memoryClass ?: 0 }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val plan = standbyPlan(
            constraints.maxWidth, constraints.maxHeight, uiState.displayWidth, uiState.displayHeight,
            uiState.config.wallpapers.uhdDecode, lowRam, heapMb, Build.VERSION.SDK_INT,
        )
        var renderer by remember(plan) { mutableStateOf(plan.renderer) }
        val current = renderer
        val fallback = { if (renderer == current) renderer = standbyFallback(current) }
        val wallpapers = uiState.config.wallpapers
        val candidates = if (wallpapers.intervalSec == 0) wallpapers.items.take(1) else wallpapers.items
        val requestHdr = hdrWallpaperEligible(
            wallpapers.hdrEnabled, uiState.config.display.layout, candidates.any { it.hdrHeadroom > 1f },
            lowRam, Build.VERSION.SDK_INT, gles, constraints.maxWidth, constraints.maxHeight,
        )
        val hdr = remember(requestHdr, uiState.displayWidth, uiState.displayHeight) {
            if (requestHdr) wallpaperHdrMode(activity) else null
        }
        var hdrFailed by remember(hdr, plan) { mutableStateOf(false) }
        if (hdr != null && !hdrFailed) {
            val gl = remember(hdr, plan, wallpapers.fitMode, wallpapers.dynamicMotion) {
                WallpaperGl(wallpapers.fitMode, hdr, plan.decodeUhd, wallpapers.dynamicMotion) { hdrFailed = true }
            }
            key(gl) { gl.Surface(onGlChanged, onHdrChanged) }
            CompositionLocalProvider(LocalWallpaperGl provides gl) { content(plan.decodeUhd) }
        } else when (current) {
            StandbyRenderer.WINDOW -> content(plan.decodeUhd)
            StandbyRenderer.DIRECT -> {
                val useGl = useGlWallpaper(uiState.config.display.layout, wallpapers.dynamicMotion,
                    wallpapers.items.map { it.file }, gles)
                var glFailed by remember { mutableStateOf(false) }
                val gl = if (useGl && !glFailed) remember(wallpapers.fitMode) {
                    WallpaperGl(wallpapers.fitMode) { glFailed = true }
                } else null
                if (gl != null) {
                    key(gl) { gl.Surface(onGlChanged) }
                    CompositionLocalProvider(LocalWallpaperGl provides gl) { content(true) }
                } else {
                    DirectStandbySurface(activity, onUhdChanged, fallback) { content(true) }
                }
            }
            else -> UhdStandbySurface(activity, onUhdChanged, fallback) { content(true) }
        }
    }
}

// Replacing the HDR GLSurfaceView during a Compose traversal can leave the new
// SurfaceView laid out but without a pre-draw. A Web change has no drawer animation
// to drive another traversal. The first-frame timers only start in surfaceCreated.
private fun SurfaceView.ensureStandbySurface(onFailure: () -> Unit) {
    addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
        private val checkSurface = Runnable {
            if (isAttachedToWindow && isShown && windowVisibility == View.VISIBLE && !holder.surface.isValid) {
                Log.w("QuickScreenDisplay", "Standby surface not created, switching renderer")
                onFailure()
            }
        }

        override fun onViewAttachedToWindow(view: View) {
            view.rootView.postInvalidateOnAnimation()
            view.postDelayed(checkSurface, 2000)
        }

        override fun onViewDetachedFromWindow(view: View) {
            view.removeCallbacks(checkSurface)
        }
    })
}

// Render the existing Compose tree straight into the UHD surface. Keeping the tree
// attached provides layout, lifecycle and animation invalidations without a second
// display and a second set of full-resolution buffers.
@Composable
private fun DirectStandbySurface(
    activity: ComponentActivity,
    onUhdChanged: (Boolean) -> Unit,
    onFailure: () -> Unit,
    content: @Composable () -> Unit,
) {
    val parent = rememberCompositionContext()
    val latestContent by rememberUpdatedState(content)
    val density = LocalDensity.current
    val scaledDensity by rememberUpdatedState(Density(density.density * 2, density.fontScale))
    AndroidView(
        modifier = Modifier.fillMaxSize(),
        factory = { context ->
            val scene = ComposeView(context).apply {
                setViewTreeLifecycleOwner(activity)
                setViewTreeSavedStateRegistryOwner(activity)
                setParentCompositionContext(parent)
                setContent {
                    CompositionLocalProvider(LocalDensity provides scaledDensity) { latestContent() }
                }
            }
            val output = SurfaceView(context)
            object : FrameLayout(context), SurfaceHolder.Callback, ViewTreeObserver.OnDrawListener {
                private var ready = false
                private var failed = false
                private val timeout = Runnable { fail() }

                init {
                    output.holder.setFormat(PixelFormat.TRANSLUCENT)
                    output.holder.setFixedSize(3840, 2160)
                    output.holder.addCallback(this)
                    output.ensureStandbySurface { fail() }
                    addView(output)
                    addView(scene, 3840, 2160)
                }

                // Only the SurfaceView belongs in the system window.
                override fun drawChild(canvas: Canvas, child: View, drawingTime: Long): Boolean =
                    child !== scene && super.drawChild(canvas, child, drawingTime)

                override fun surfaceCreated(holder: SurfaceHolder) {
                    viewTreeObserver.addOnDrawListener(this)
                    postDelayed(timeout, 4000)
                    invalidate()
                }

                override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) {
                    if (w != 3840 || h != 2160) fail()
                }

                override fun surfaceDestroyed(holder: SurfaceHolder) {
                    viewTreeObserver.removeOnDrawListener(this)
                    removeCallbacks(timeout)
                    ready = false
                    onUhdChanged(false)
                }

                private fun fail() {
                    if (!failed) {
                        failed = true
                        Log.w("QuickScreenDisplay", "Direct standby unavailable, trying presentation")
                        onFailure()
                    }
                }

                override fun onDraw() {
                    val surface = output.holder.surface
                    if (failed || !surface.isValid || !scene.isLaidOut) return
                    try {
                        val canvas = surface.lockHardwareCanvas()
                        try {
                            check(scene.width == 3840 && scene.height == 2160)
                            scene.draw(canvas)
                        } finally {
                            surface.unlockCanvasAndPost(canvas)
                        }
                        if (!ready) {
                            removeCallbacks(timeout)
                            ready = true
                            Log.i("QuickScreenDisplay", "Direct standby frame 3840x2160")
                            onUhdChanged(true)
                        }
                    } catch (e: android.view.Surface.OutOfResourcesException) {
                        fail()
                    } catch (e: RuntimeException) {
                        Log.w("QuickScreenDisplay", "Direct standby draw failed", e)
                        fail()
                    }
                }
            }
        },
    )
}

// A private, non-mirroring display keeps the activity and its remote controls on the
// main display. Older Android releases cannot embed the Compose tree via the UHD host.
private fun SurfaceView.presentStandby(root: ComposeView, onFrame: () -> Unit, onFailure: () -> Unit): () -> Unit {
    val manager = checkNotNull(context.getSystemService(DisplayManager::class.java))
    val virtual = checkNotNull(manager.createVirtualDisplay(
        "QuickScreen Standby", 3840, 2160, resources.displayMetrics.densityDpi * 2,
        holder.surface, DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY,
    ))
    var presentation: Presentation? = null
    val release: () -> Unit = {
        try {
            presentation?.setOnDismissListener(null)
            presentation?.dismiss()
        } finally {
            virtual.release()
        }
    }
    try {
        val dialog = Presentation(context, virtual.display, android.R.style.Theme_Material_NoActionBar_Fullscreen)
        presentation = dialog
        val window = checkNotNull(dialog.window)
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED)
        dialog.setContentView(root)
        dialog.setOnDismissListener { onFailure() }
        val listener = object : Window.OnFrameMetricsAvailableListener {
            override fun onFrameMetricsAvailable(w: Window, metrics: android.view.FrameMetrics, dropped: Int) {
                w.removeOnFrameMetricsAvailableListener(this)
                onFrame()
            }
        }
        dialog.show()
        window.addOnFrameMetricsAvailableListener(listener, handler)
    } catch (e: RuntimeException) {
        release()
        throw e
    }
    return release
}

@RequiresApi(34)
@Suppress("DEPRECATION")
private fun SurfaceView.embedStandby(root: ComposeView, onFrame: () -> Unit): () -> Unit {
    val child = SurfaceControlViewHost(context, display, hostToken)
    try {
        root.viewTreeObserver.registerFrameCommitCallback { onFrame() }
        child.setView(root, 3840, 2160)
        setChildSurfacePackage(checkNotNull(child.surfacePackage))
    } catch (e: RuntimeException) {
        child.release()
        throw e
    }
    return child::release
}

@Composable
private fun UhdStandbySurface(
    activity: ComponentActivity,
    onUhdChanged: (Boolean) -> Unit,
    onFailure: () -> Unit,
    content: @Composable () -> Unit,
) {
    val parent = rememberCompositionContext()
    val latestContent by rememberUpdatedState(content)
    val density = LocalDensity.current
    val scaledDensity by rememberUpdatedState(Density(density.density * 2, density.fontScale))
    AndroidView(
        modifier = Modifier.fillMaxSize(),
        factory = { context ->
            SurfaceView(context).apply {
                // An extra opaque resize plane pushes the embedded child into the
                // 1080p client target on some TVs. Keep the HUD above the surface.
                holder.setFormat(PixelFormat.TRANSLUCENT)
                holder.setFixedSize(3840, 2160)
                ensureStandbySurface(onFailure)
                holder.addCallback(object : SurfaceHolder.Callback {
                    private var release: (() -> Unit)? = null
                    private var current: ComposeView? = null
                    private val timeout = Runnable {
                        Log.w("QuickScreenDisplay", "No UHD standby frame, using activity window")
                        onFailure()
                    }

                    override fun surfaceCreated(holder: SurfaceHolder) {
                        postDelayed(timeout, 4000)
                        try {
                            val root = ComposeView(context).apply {
                                setViewTreeLifecycleOwner(activity)
                                setViewTreeSavedStateRegistryOwner(activity)
                                setParentCompositionContext(parent)
                                setContent {
                                    CompositionLocalProvider(LocalDensity provides scaledDensity) {
                                        latestContent()
                                    }
                                }
                            }
                            current = root
                            val committed = {
                                if (current === root) {
                                    removeCallbacks(timeout)
                                    if (root.width == 3840 && root.height == 2160) {
                                        Log.i("QuickScreenDisplay", "Standby frame 3840x2160")
                                        onUhdChanged(true)
                                    } else {
                                        onFailure()
                                    }
                                }
                            }
                            release = if (Build.VERSION.SDK_INT >= 34) {
                                embedStandby(root, committed)
                            } else {
                                presentStandby(root, committed) { if (current === root) onFailure() }
                            }
                        } catch (e: RuntimeException) {
                            Log.w("QuickScreenDisplay", "UHD standby unavailable, using activity window", e)
                            onFailure()
                        }
                    }

                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) {
                        if (w != 3840 || h != 2160) onFailure()
                    }

                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        removeCallbacks(timeout)
                        current = null
                        release?.invoke()
                        release = null
                        onUhdChanged(false)
                    }
                })
            }
        },
    )
}
