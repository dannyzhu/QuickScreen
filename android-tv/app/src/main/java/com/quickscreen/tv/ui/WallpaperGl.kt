package com.quickscreen.tv.ui

import android.graphics.Bitmap
import android.graphics.drawable.BitmapDrawable
import android.opengl.GLES20.*
import android.opengl.GLSurfaceView
import android.opengl.GLUtils
import android.os.Build
import android.os.SystemClock
import com.quickscreen.tv.config.wallpaperCompanions
import android.util.Log
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import coil.Coil
import coil.request.CachePolicy
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicReference
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10

internal val LocalWallpaperGl = staticCompositionLocalOf<WallpaperGl?> { null }

internal fun useGlWallpaper(layout: String, motion: Boolean, files: List<String>, gles: Int): Boolean =
    layout == "immersive" && motion && gles >= 0x20000 && files.isNotEmpty() &&
        files.none { it.startsWith("builtin://") }

internal fun wallpaperPhase(elapsedMs: Long): Float {
    val cycle = (elapsedMs.coerceAtLeast(0) % 36_000L) / 18_000f
    return if (cycle <= 1f) cycle else 2f - cycle
}

internal data class WallpaperUv(val sx: Float, val sy: Float, val dx: Float, val dy: Float)

internal fun wallpaperUv(w: Int, h: Int, fit: String, phase: Float, invert: Boolean, motion: Boolean = true): WallpaperUv {
    val frame = computeWallpaperMotionFrame(motion, fit, 3840f, 2160f, w, h, phase, invert)
    val ratio = if (fit == "contain") minOf(3840f / w, 2160f / h) else maxOf(3840f / w, 2160f / h)
    val width = w * ratio * frame.scale
    val height = h * ratio * frame.scale
    val sx = 3840f / width
    val sy = 2160f / height
    return WallpaperUv(sx, sy, (1f - sx) / 2 - frame.translationXPx / width,
        (1f - sy) / 2 - frame.translationYPx / height)
}

@Composable
internal fun WallpaperGl.Surface(onUhdChanged: (Boolean) -> Unit, onHdrChanged: (String?) -> Unit = {}) {
    AndroidView(
        modifier = Modifier.fillMaxSize(),
        factory = { context ->
            GLSurfaceView(context).apply {
                setEGLContextClientVersion(2)
                if (hdr != null && Build.VERSION.SDK_INT >= 26) configureHdr(hdr, ::fail)
                else setEGLConfigChooser(8, 8, 8, 0, 0, 0)
                holder.setFixedSize(frameWidth, frameHeight)
                wake = { requestRender() }
                setRenderer(this@Surface)
                if (!motion) renderMode = GLSurfaceView.RENDERMODE_WHEN_DIRTY
            }
        },
    )
    DisposableEffect(this) {
        onDispose { wake = null; onUhdChanged(false); onHdrChanged(null) }
    }
    LaunchedEffect(this) {
        if (withTimeoutOrNull(5000) { firstFrame.await() } == true) {
            onUhdChanged(uhd)
            onHdrChanged(hdr?.label)
        } else fail()
    }
}

@Composable
internal fun WallpaperGl.Load(spec: WallpaperSlideSpec, headroom: Float, onDecoded: (Pair<Int, Int>?) -> Unit) {
    val context = LocalContext.current
    DisposableEffect(this) { onDispose { onDecoded(null) } }
    LaunchedEffect(this, spec.slideKey, headroom) {
        val file = spec.localFile
        if (file == null) {
            if (spec.wallpaperFile?.startsWith("builtin://") != true) return@LaunchedEffect fail()
            val gradient = Bitmap.createBitmap(256, 144, Bitmap.Config.ARGB_8888)
            val paint = android.graphics.Paint().apply {
                shader = android.graphics.LinearGradient(0f, 0f, 256f, 144f,
                    intArrayOf(0xFF1E3A8A.toInt(), 0xFF0F172A.toInt(), 0xFF312E81.toInt()),
                    null, android.graphics.Shader.TileMode.CLAMP)
            }
            android.graphics.Canvas(gradient).drawPaint(paint)
            submit(spec.slideKey, gradient, false, null, 1f)
            onDecoded(null)
            return@LaunchedEffect
        }
        suspend fun load(source: java.io.File, key: String, isGain: Boolean): Bitmap? {
            val req = wallpaperRequest(context, source, key, uhd).newBuilder()
                .apply { if (isGain) size(if (uhd) 1920 else 960, if (uhd) 1080 else 540) }
                .allowHardware(false).memoryCachePolicy(CachePolicy.DISABLED).build()
            return (Coil.imageLoader(context).execute(req).drawable as? BitmapDrawable)?.bitmap
        }
        val bitmap = load(file, spec.slideKey, false) ?: return@LaunchedEffect fail()
        val gain = if (hdr != null && headroom > 1f) {
            val name = wallpaperCompanions(file.name).getOrNull(1) ?: return@LaunchedEffect fail()
            load(java.io.File(file.parentFile, name), spec.slideKey + ":gain", true)
                ?: return@LaunchedEffect fail()
        } else null
        submit(spec.slideKey, bitmap, ((spec.wallpaperFile?.hashCode() ?: 0) and 1) != 0, gain, headroom)
        onDecoded(bitmap.width to bitmap.height)
    }
}

// The GL thread owns both textures. Upload once, then use two sets of texture
// coordinates and one fullscreen pass, without allocating an offscreen fade layer.
internal class WallpaperGl(
    private val fit: String,
    val hdr: WallpaperHdr? = null,
    val uhd: Boolean = true,
    val motion: Boolean = true,
    private val fallback: () -> Unit,
) : GLSurfaceView.Renderer {
    val frameWidth = if (uhd) 3840 else 1920
    val frameHeight = if (uhd) 2160 else 1080
    @Volatile var wake: (() -> Unit)? = null
    private data class Upload(val key: String, val bitmap: Bitmap, val invert: Boolean,
                              val gain: Bitmap?, val headroom: Float)
    private data class Slide(val key: String, val id: Int, val gain: Int, val headroom: Float, val w: Int, val h: Int, val invert: Boolean, val start: Long)
    private val pending = AtomicReference<Upload?>()
    private var active: Slide? = null
    private var outgoing: Slide? = null
    private class Program(val id: Int) {
        val uv0 = glGetUniformLocation(id, "transform0")
        val uv1 = glGetUniformLocation(id, "transform1")
        val gain0 = glGetUniformLocation(id, "boost0")
        val gain1 = glGetUniformLocation(id, "boost1")
        val fade = glGetUniformLocation(id, "fade")
    }
    private lateinit var single: Program
    private lateinit var blend: Program
    private var sized = false
    @Volatile private var failed = false
    val firstFrame = CompletableDeferred<Boolean>()
    private val quad = ByteBuffer.allocateDirect(32).order(ByteOrder.nativeOrder()).asFloatBuffer().apply {
        put(floatArrayOf(-1f, 1f, -1f, -1f, 1f, 1f, 1f, -1f))
        position(0)
    }

    fun submit(key: String, bitmap: Bitmap, invert: Boolean, gain: Bitmap?, headroom: Float) {
        pending.set(Upload(key, bitmap, invert, gain, headroom))
        wake?.invoke()
    }

    fun fail() {
        if (!failed) {
            failed = true
            pending.set(null)
            Log.w("QuickScreenDisplay", "Wallpaper GL unavailable, using canvas")
            fallback()
        }
    }

    private inline fun guarded(block: () -> Unit) {
        if (failed) return
        try {
            block()
            check(glGetError() == GL_NO_ERROR)
        } catch (e: RuntimeException) {
            Log.w("QuickScreenDisplay", "Wallpaper GL error", e)
            fail()
        }
    }

    override fun onSurfaceCreated(gl: GL10, config: EGLConfig) = guarded {
        // A replacement EGL context has lost its textures. Re-enter the existing
        // canvas path rather than retaining full CPU copies for the entire slideshow.
        check(!firstFrame.isCompleted)
        val maxSize = IntArray(1)
        glGetIntegerv(GL_MAX_TEXTURE_SIZE, maxSize, 0)
        check(maxSize[0] >= frameWidth)
        single = program(false)
        blend = program(true)
        glDisable(GL_DEPTH_TEST)
        glDisable(GL_BLEND)
        glVertexAttribPointer(0, 2, GL_FLOAT, false, 0, quad)
        glEnableVertexAttribArray(0)
    }

    override fun onSurfaceChanged(gl: GL10, width: Int, height: Int) = guarded {
        check(width == frameWidth && height == frameHeight)
        glViewport(0, 0, width, height)
        sized = true
    }

    // Retain at most two slides with their optional gain maps. When cycling back to the previous slide
    // we can reuse it; for another image free that slot before uploading.
    private fun promote(upload: Upload) {
        if (upload.key == active?.key) return
        val spare = outgoing
        val next = if (spare != null && spare.key == upload.key) {
            spare.copy(start = SystemClock.elapsedRealtime())
        } else {
            if (spare != null) glDeleteTextures(2, intArrayOf(spare.id, spare.gain), 0)
            val base = uploadTexture(upload.bitmap)
            val gain = upload.gain?.let(::uploadTexture) ?: 0
            Slide(upload.key, base, gain, if (gain == 0) 1f else upload.headroom.coerceIn(1f, 16f),
                upload.bitmap.width, upload.bitmap.height, upload.invert, SystemClock.elapsedRealtime())
        }
        outgoing = active
        active = next
    }

    private fun uploadTexture(bitmap: Bitmap): Int {
        val ids = IntArray(1)
        glGenTextures(1, ids, 0)
        glActiveTexture(GL_TEXTURE0)
        glBindTexture(GL_TEXTURE_2D, ids[0])
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR)
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR)
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)
        GLUtils.texImage2D(GL_TEXTURE_2D, 0, bitmap, 0)
        check(glGetError() == GL_NO_ERROR)
        return ids[0]
    }

    override fun onDrawFrame(gl: GL10) = guarded {
        if (!sized) return@guarded
        val current = active
        if (outgoing == null || current == null ||
            SystemClock.elapsedRealtime() - current.start >= WALLPAPER_CROSSFADE_DURATION_MS) {
            pending.getAndSet(null)?.let(::promote)
        }
        glClear(GL_COLOR_BUFFER_BIT)
        val slide = active ?: return@guarded
        val now = SystemClock.elapsedRealtime()
        val age = now - slide.start
        val previous = outgoing?.takeIf { age < WALLPAPER_CROSSFADE_DURATION_MS }
        val program = if (previous == null) single else blend
        glUseProgram(program.id)
        bind(program.uv0, program.gain0, slide, GL_TEXTURE0, now)
        if (previous != null) {
            bind(program.uv1, program.gain1, previous, GL_TEXTURE1, now)
            val p = age.toFloat() / WALLPAPER_CROSSFADE_DURATION_MS
            glUniform1f(program.fade, FastOutSlowInEasing.transform(p))
        }
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4)
        if (!motion && (previous != null || pending.get() != null)) wake?.invoke()
        if (!firstFrame.isCompleted) {
            check(glGetError() == GL_NO_ERROR)
            firstFrame.complete(true)
            Log.i("QuickScreenDisplay", "Wallpaper GLES ${frameWidth}x$frameHeight ${hdr?.label ?: "SDR"}")
        }
    }

    private fun bind(location: Int, boost: Int, slide: Slide, unit: Int, now: Long) {
        glActiveTexture(unit)
        glBindTexture(GL_TEXTURE_2D, slide.id)
        if (hdr != null) {
            glActiveTexture(unit + 2)
            glBindTexture(GL_TEXTURE_2D, if (slide.gain == 0) slide.id else slide.gain)
            glUniform1f(boost, slide.headroom - 1f)
        }
        val uv = wallpaperUv(slide.w, slide.h, fit, wallpaperPhase(now - slide.start), slide.invert, motion)
        glUniform4f(location, uv.sx, uv.sy, uv.dx, uv.dy)
    }

    private fun program(fade: Boolean): Program {
        val defines = (if (hdr != null) "#define HDR\n" else "") +
            (if (hdr == WallpaperHdr.PQ) "#define PQ\n" else "") +
            (if (fade) "#define FADE\n" else "") + (if (fit == "contain") "#define FIT\n" else "")
        val id = glCreateProgram()
        fun attach(type: Int, source: String) {
            val shader = glCreateShader(type)
            glShaderSource(shader, defines + source)
            glCompileShader(shader)
            val status = IntArray(1)
            glGetShaderiv(shader, GL_COMPILE_STATUS, status, 0)
            check(status[0] == GL_TRUE) { glGetShaderInfoLog(shader) }
            glAttachShader(id, shader)
            glDeleteShader(shader)
        }
        attach(GL_VERTEX_SHADER, VERTEX)
        attach(GL_FRAGMENT_SHADER, FRAGMENT)
        glBindAttribLocation(id, 0, "pos")
        glLinkProgram(id)
        val status = IntArray(1)
        glGetProgramiv(id, GL_LINK_STATUS, status, 0)
        check(status[0] == GL_TRUE) { glGetProgramInfoLog(id) }
        glUseProgram(id)
        glUniform1i(glGetUniformLocation(id, "image0"), 0)
        if (fade) glUniform1i(glGetUniformLocation(id, "image1"), 1)
        if (hdr != null) {
            glUniform1i(glGetUniformLocation(id, "map0"), 2)
            if (fade) glUniform1i(glGetUniformLocation(id, "map1"), 3)
        }
        return Program(id)
    }
}

private const val VERTEX = """
attribute vec2 pos;
uniform vec4 transform0, transform1;
varying highp vec2 uv0, uv1;
void main() {
    gl_Position = vec4(pos, 0.0, 1.0);
    vec2 uv = vec2(pos.x, -pos.y) * 0.5 + 0.5;
    uv0 = uv * transform0.xy + transform0.zw;
    uv1 = uv * transform1.xy + transform1.zw;
}
"""

private const val FRAGMENT = """
#ifdef HDR
precision highp float;
#else
precision mediump float;
#endif
varying highp vec2 uv0, uv1;
uniform sampler2D image0, image1;
uniform float fade;
#ifdef HDR
uniform sampler2D map0, map1;
uniform float boost0, boost1;
// Apple's reference equation uses a Rec.709 gain plane and linear-light base.
vec3 restoreGain(vec3 rgb, float g, float boost) {
    vec3 linear = mix(rgb / 12.92, pow((rgb + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), rgb));
    float gain = g < 0.081 ? g / 4.5 : pow((g + 0.099) / 1.099, 1.0 / 0.45);
    return linear * (1.0 + boost * gain);
}
#ifdef PQ
vec3 toPQ(vec3 linear) {
    mat3 to2020 = mat3(0.627404,0.069097,0.016391, 0.329283,0.919540,0.088013, 0.043313,0.011362,0.895595);
    vec3 y = pow(to2020 * linear * 0.0203, vec3(0.1593017578125));
    return pow((0.8359375 + 18.8515625*y) / (1.0 + 18.6875*y), vec3(78.84375));
}
#endif
#endif
vec3 readSlide(sampler2D image, highp vec2 uv) {
#ifdef FIT
    if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0)))) return vec3(0.0);
#endif
    return texture2D(image, uv).rgb;
}
void main() {
    vec3 color = readSlide(image0, uv0);
#ifdef HDR
    color = restoreGain(color, texture2D(map0, uv0).r, boost0);
#endif
#ifdef FADE
    vec3 other = readSlide(image1, uv1);
#ifdef HDR
    other = restoreGain(other, texture2D(map1, uv1).r, boost1);
#endif
    color = mix(other, color, fade);
#endif
#ifdef PQ
    color = toPQ(color);
#endif
    gl_FragColor = vec4(color, 1.0);
}
"""
