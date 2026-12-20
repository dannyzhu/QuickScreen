package com.quickscreen.tv.ui

import android.app.Activity
import android.graphics.PixelFormat
import android.opengl.GLSurfaceView
import android.os.Build
import android.util.Log
import android.view.Display
import androidx.annotation.RequiresApi
import javax.microedition.khronos.egl.EGL10
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.egl.EGLContext
import javax.microedition.khronos.egl.EGLDisplay
import javax.microedition.khronos.egl.EGLSurface

internal fun hdrWallpaperEligible(
    enabled: Boolean, layout: String, hasGain: Boolean, lowRam: Boolean, sdk: Int,
    gles: Int, width: Int, height: Int,
): Boolean = enabled && layout == "immersive" && hasGain && !lowRam && sdk >= 26 &&
    gles >= 0x30000 && ((width == 1920 && height == 1080) || (width == 3840 && height == 2160))

private const val COLORSPACE = 0x309D // EGL_GL_COLORSPACE_KHR

internal enum class WallpaperHdr(val extension: String, val space: Int, val label: String) {
    PQ("EGL_EXT_gl_colorspace_bt2020_pq", 0x3340, "HDR BT.2020 PQ 10bit"),
    LINEAR("EGL_EXT_gl_colorspace_scrgb_linear", 0x3350, "HDR scRGB FP16");

    fun config(egl: EGL10, display: EGLDisplay): EGLConfig? {
        val bits = if (this == LINEAR) 16 else 10
        val attrs = intArrayOf(
            EGL10.EGL_RED_SIZE, bits, EGL10.EGL_GREEN_SIZE, bits, EGL10.EGL_BLUE_SIZE, bits,
            EGL10.EGL_ALPHA_SIZE, if (this == LINEAR) 16 else 2,
            EGL10.EGL_SURFACE_TYPE, EGL10.EGL_WINDOW_BIT, EGL10.EGL_RENDERABLE_TYPE, 4,
        ) + (if (this == LINEAR) intArrayOf(0x3339, 0x333B) else intArrayOf()) + EGL10.EGL_NONE
        val configs = arrayOfNulls<EGLConfig>(1)
        val count = IntArray(1)
        return if (egl.eglChooseConfig(display, attrs, configs, 1, count) && count[0] > 0) configs[0] else null
    }
}

// A display advertising HDR video does not imply that its GPU exposes an HDR window.
@Suppress("DEPRECATION")
internal fun wallpaperHdrMode(activity: Activity): WallpaperHdr? {
    if (Build.VERSION.SDK_INT < 26) return null
    val display = activity.windowManager.defaultDisplay
    val types = display.hdrCapabilities?.supportedHdrTypes ?: return null
    if (Display.HdrCapabilities.HDR_TYPE_HDR10 !in types) return null
    return runCatching {
        val egl = EGLContext.getEGL() as EGL10
        val d = egl.eglGetDisplay(EGL10.EGL_DEFAULT_DISPLAY)
        if (!egl.eglInitialize(d, IntArray(2))) return null
        try {
            val ext = egl.eglQueryString(d, EGL10.EGL_EXTENSIONS).orEmpty().split(' ')
            WallpaperHdr.entries.firstOrNull { it.extension in ext && it.config(egl, d) != null }
        } finally {
            egl.eglTerminate(d)
        }
    }.getOrNull().also { Log.i("QuickScreenDisplay", "HDR wallpaper EGL: ${it ?: "SDR fallback"}") }
}

@RequiresApi(26)
internal fun GLSurfaceView.configureHdr(mode: WallpaperHdr, fail: () -> Unit) {
    holder.setFormat(if (mode == WallpaperHdr.LINEAR) PixelFormat.RGBA_F16 else PixelFormat.RGBA_1010102)
    setEGLConfigChooser { egl, display ->
        // The probe and renderer use different threads. Never draw HDR pixels on an SDR config.
        mode.config(egl, display) ?: run {
            fail()
            val fallback = arrayOfNulls<EGLConfig>(1)
            egl.eglChooseConfig(display, intArrayOf(EGL10.EGL_RENDERABLE_TYPE, 4, EGL10.EGL_NONE), fallback, 1, IntArray(1))
            fallback[0]
        }
    }
    setEGLWindowSurfaceFactory(object : GLSurfaceView.EGLWindowSurfaceFactory {
        override fun createWindowSurface(egl: EGL10, d: EGLDisplay, cfg: EGLConfig, window: Any): EGLSurface {
            val surface = runCatching {
                egl.eglCreateWindowSurface(d, cfg, window, intArrayOf(COLORSPACE, mode.space, EGL10.EGL_NONE))
            }.getOrNull()
            if (surface == null || surface == EGL10.EGL_NO_SURFACE) {
                fail()
                return EGL10.EGL_NO_SURFACE
            }
            val actual = IntArray(1)
            if (!egl.eglQuerySurface(d, surface, COLORSPACE, actual) || actual[0] != mode.space) {
                egl.eglDestroySurface(d, surface)
                fail()
                return EGL10.EGL_NO_SURFACE
            }
            return surface
        }

        override fun destroySurface(egl: EGL10, d: EGLDisplay, surface: EGLSurface) {
            egl.eglDestroySurface(d, surface)
        }
    })
}
