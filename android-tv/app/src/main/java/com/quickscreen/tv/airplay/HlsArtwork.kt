@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.quickscreen.tv.airplay

import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.datasource.DataSink
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TeeDataSource
import androidx.media3.exoplayer.hls.HlsDataSourceFactory
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

// Fragmented MP4 does not always propagate the iTunes cover via MediaMetadata.
// Inspect only the first load per media stream, never issue another request.
internal fun previewSources(factory: DataSource.Factory, preview: StartupPreview?): HlsDataSourceFactory {
    val main = Handler(Looper.getMainLooper())
    return HlsDataSourceFactory { type ->
        val source = factory.createDataSource()
        if (type == C.DATA_TYPE_MEDIA && preview != null && preview.waiting) {
            TeeDataSource(source, InitArtworkSink { main.post { preview.offer(it) } })
        } else source
    }
}

private const val MAX_INIT_BYTES = 2_097_152 + 128 * 1024

private class InitArtworkSink(private val offer: (ByteArray) -> Unit) : DataSink {
    private var first = true
    private var buffer: ByteArrayOutputStream? = null

    override fun open(dataSpec: DataSpec) {
        if (first && dataSpec.length <= MAX_INIT_BYTES) buffer = ByteArrayOutputStream()
        first = false
    }

    override fun write(data: ByteArray, offset: Int, length: Int) {
        val bytes = buffer ?: return
        // Skip TS, WebM and ordinary media fragments without buffering them.
        if (length > MAX_INIT_BYTES - bytes.size() || (bytes.size() == 0 && length >= 8 &&
                data.decodeToString(offset + 4, offset + 8) != "ftyp")) {
            buffer = null
            return
        }
        bytes.write(data, offset, length)
    }

    override fun close() {
        val bytes = buffer ?: return
        buffer = null
        hlsArtwork(bytes.toByteArray())?.let(offer)
    }
}

// Strictly bounded, non-recursive walk. Skip unsupported extended box sizes,
// never search raw frame data for a JPEG signature or trust a declared length.
internal fun hlsArtwork(bytes: ByteArray): ByteArray? {
    val input = ByteBuffer.wrap(bytes)
    for (tag in listOf("moov", "udta", "meta", "ilst", "covr", "data")) {
        val wanted = ByteBuffer.wrap(tag.toByteArray()).int
        while (true) {
            if (input.remaining() < 8) return null
            val start = input.position()
            val size = input.int
            if (size < 8 || size > input.limit() - start) return null
            if (input.int == wanted) {
                input.limit(start + size)
                val skip = when (tag) {
                    "meta" -> 4 // version and flags
                    "data" -> 8 // type and locale
                    else -> 0
                }
                if (input.remaining() < skip) return null
                input.position(input.position() + skip)
                break
            }
            input.position(start + size)
        }
    }
    return bytes.copyOfRange(input.position(), input.limit())
}
