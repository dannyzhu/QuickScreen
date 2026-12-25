package com.quickscreen.tv.airplay

import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

class HlsArtworkTest {
    private fun box(type: String, body: ByteArray) = ByteBuffer.allocate(body.size + 8)
        .putInt(body.size + 8).put(type.toByteArray()).put(body).array()

    private val image = byteArrayOf(-1, -40, -1, -32, 0, 0, 0, 0)
    private val cover = box("covr", box("data", ByteArray(8) + image))
    private val init = box("ftyp", ByteArray(8)) + box("moov", box("udta",
        box("meta", ByteArray(4) + box("ilst", box("free", ByteArray(0)) + cover))))

    @Test fun extractsOnlyNestedCoverFromMovieMetadata() {
        assertArrayEquals(image, hlsArtwork(init))
        assertNull(hlsArtwork(box("mdat", init)))
        assertNull(hlsArtwork(box("moov", cover)))
    }

    @Test fun malformedOrTruncatedBoxesLeavePlaybackAlone() {
        for (size in init.indices) assertNull(hlsArtwork(init.copyOf(size)))
        for (size in listOf(-1, 0, 1, 7, Int.MAX_VALUE)) {
            assertNull(hlsArtwork(ByteBuffer.wrap(init.copyOf()).putInt(16, size).array()))
        }
    }
}
