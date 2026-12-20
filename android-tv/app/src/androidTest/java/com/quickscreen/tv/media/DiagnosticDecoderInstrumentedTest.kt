package com.quickscreen.tv.media

import android.os.SystemClock
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Run only on an idle Android device. No network, audio, display, or capture permissions are used. */
class DiagnosticDecoderInstrumentedTest {
    @Test
    fun silentAvcDecodeRecoversFromCancellationAndRunChanges() {
        // Fixture: one IDR with SPS/PPS, generated using FFmpeg's color=black:size=1280x720:rate=30
        // and libx264 baseline level 3.1, keyint=1:bframes=0:threads=1, removing the SEI.
        val bytes = InstrumentationRegistry.getInstrumentation().context.assets.open("black-720p.h264")
            .use { it.readBytes() }
        val input = ByteBuffer.allocateDirect(bytes.size).apply { put(bytes) }
        val counts = mutableMapOf<Long, Int>()
        val decoder = DiagnosticDecoder { id, frames, totalUs, hardware ->
            assertTrue(frames > counts.getOrDefault(id, 0))
            assertTrue(totalUs > 0)
            assertTrue(hardware in -1..1)
            counts[id] = frames
        }

        fun submit(id: Long) {
            input.rewind()
            decoder.frame(id, input)
        }

        fun decodeRun(id: Long) {
            repeat(12) {
                submit(id)
                repeat(8) {
                    SystemClock.sleep(4)
                    decoder.tick()
                }
            }
            val deadline = SystemClock.elapsedRealtime() + 1_000
            decoder.finish(id)
            while (counts.getOrDefault(id, 0) < 12 && SystemClock.elapsedRealtime() < deadline) {
                decoder.finish(id)
                SystemClock.sleep(4)
            }
            assertEquals("Expected all AVC outputs for run $id, got $counts", 12, counts.getOrDefault(id, 0))
        }

        try {
            submit(1)
            decoder.close() // cancel before first output
            decoder.tick()
            assertTrue(counts.isEmpty())
            decodeRun(2)
            val previous = counts[2]
            decodeRun(3) // restart without an intervening idle poll
            assertEquals(previous, counts[2])
            assertEquals(setOf(2L, 3L), counts.keys)
        } finally {
            decoder.close()
        }
    }
}
