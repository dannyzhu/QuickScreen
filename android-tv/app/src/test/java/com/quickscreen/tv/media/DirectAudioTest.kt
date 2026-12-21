package com.quickscreen.tv.media

import com.quickscreen.tv.airplay.QuickScreenCoreBridge
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class DirectAudioTest {
    private class Output : PcmOutput {
        val captured = ByteArrayOutputStream()
        override var playbackHead = 0
        override val underruns = 3
        var reject = false
        var supportsSpeed = true
        val speeds = java.util.concurrent.CopyOnWriteArrayList<Float>()
        override fun setSpeed(speed: Float): Boolean {
            speeds.add(speed)
            return supportsSpeed
        }
        var muted = false
        var stopped = false
        var onWrite: (() -> Unit)? = null
        override fun write(data: ByteArray, offset: Int, size: Int, blocking: Boolean): Int {
            if (reject) return -6
            val count = minOf(960, size)
            captured.write(data, offset, count)
            onWrite?.invoke()
            return count
        }
        override fun volume(mute: Boolean) { muted = mute }
        override fun stop() { stopped = true }
        override fun flush() {}
    }

    @Test fun producerCanReceiveWhileWriterIsBlockedThenDrainsAtNormalSpeedWithoutLosingSamples() {
        verifyBurst(supportsSpeed = true)
    }

    @Test fun unavailablePitchPreservingRateKeepsPlayingAllSamples() {
        verifyBurst(supportsSpeed = false)
    }

    private fun verifyBurst(supportsSpeed: Boolean) {
        val release = CountDownLatch(1)
        val started = CountDownLatch(1)
        val complete = CountDownLatch(48)
        val output = Output().apply {
            this.supportsSpeed = supportsSpeed
            onWrite = {
                started.countDown()
                release.await(2, TimeUnit.SECONDS)
                playbackHead += 240
                complete.countDown()
            }
        }
        val sink = LowLatencyAudioSink()
        sink.outputFactory = { output }
        sink.startDirect("burst")
        val stream = requireNotNull(sink.direct)
        val packets = List(24) { id -> ByteArray(1920) { id.toByte() } }
        val start = System.nanoTime()
        fun send(i: Int) = stream.enqueue(packets[i], i * 10L, start + i * 10_000_000L)
        try {
            for (i in 0..3) send(i)
            assertTrue(started.await(1, TimeUnit.SECONDS))
            for (i in 4..23) send(i)
            assertTrue(stream.snapshot().pendingMs >= 200)
            release.countDown()
            assertTrue(complete.await(1, TimeUnit.SECONDS))
            assertArrayEquals(packets.fold(ByteArray(0)) { bytes, packet -> bytes + packet }, output.captured.toByteArray())
            if (supportsSpeed) {
                assertTrue(output.speeds.contains(1.10f))
                assertEquals(1f, output.speeds.last())
            } else {
                assertTrue(stream.snapshot().fixedRate)
                assertEquals(1, output.speeds.count { it > 1f })
            }
            assertEquals(1f, stream.snapshot().speed)
            assertEquals(0, stream.snapshot().pendingMs)
        } finally {
            release.countDown()
            sink.stopDirect()
        }
    }

    @Test fun shortStreamDrainsOnTimeoutAndCanBeCancelledDuringPrebuffer() {
        val playback = CountDownLatch(2)
        val output = Output().apply { onWrite = { playback.countDown() } }
        val sink = LowLatencyAudioSink()
        sink.outputFactory = { output }
        sink.startDirect("short")
        try {
            requireNotNull(sink.direct).enqueue(ByteArray(1920), 0)
            assertTrue(playback.await(1, TimeUnit.SECONDS))
            assertEquals(1920, output.captured.size())
            sink.startDirect("next")
            val active = requireNotNull(sink.direct)
            active.enqueue(ByteArray(1920), 20)
            sink.stopDirect()
            assertEquals(0, active.snapshot().pendingMs)
            assertEquals(1920, output.captured.size())
        } finally {
            sink.stop()
        }
    }

    @Test fun directFallsBackWhenLowLatencyTrackCannotStartAndReportsRealPlayback() {
        val output = Output()
        val sink = LowLatencyAudioSink()
        sink.outputFactory = { throw UnsupportedOperationException() }
        sink.fallbackFactory = { output }
        sink.startDirect("first")
        val stream = requireNotNull(sink.direct)
        try {
            assertTrue(stream.snapshot().fallback)
            assertNull(stream.snapshot().ageMs)
            stream.write(ByteArray(1920), 0)
            assertFalse(stream.snapshot().signal)
            assertEquals(10L, stream.snapshot().queuedMs)
            assertNull(stream.snapshot().positionMs)
            output.playbackHead = 720
            stream.write(ByteArray(1920) { 100 }, 10)
            val playing = stream.snapshot()
            assertTrue(playing.signal)
            assertNotNull(playing.positionMs)
            assertEquals(5L, playing.queuedMs)
            assertEquals(3, playing.underruns)
            output.reject = true
            stream.write(ByteArray(1920), 20)
            assertEquals(1, stream.snapshot().writeErrors)
        } finally {
            sink.stop()
        }
    }

    @Test fun switchingToAirPlayWhileAudioWriteIsBlockedCancelsTheRemainder() {
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val old = Output().apply {
            onWrite = { entered.countDown(); resume.await(2, TimeUnit.SECONDS) }
        }
        val raop = Output()
        val sink = LowLatencyAudioSink(videoPtsMsProvider = { 500L })
        sink.outputFactory = { hz -> if (hz == 48_000) old else raop }
        sink.startDirect("old")
        val stream = requireNotNull(sink.direct)
        val writer = thread { stream.write(ByteArray(1920), 800) }
        try {
            assertTrue(entered.await(1, TimeUnit.SECONDS))
            sink.start(44_100)
            assertTrue(old.stopped)
            assertNull(sink.directPositionMs())
            sink.writePcm(ByteArray(400), 300) // RAOP retains its original lip sync.
            assertEquals(0, raop.captured.size())
            sink.writePcm(ByteArray(400), 500)
        } finally {
            resume.countDown()
            writer.join(1000)
            sink.stop()
        }
        assertFalse(writer.isAlive)
        assertEquals(960, old.captured.size())
        assertEquals(400, raop.captured.size())
    }

    @Test fun directNeverReadsVideoOrPadsOrDropsAudioEvenWithPartialWrites() {
        val output = Output()
        val sink = LowLatencyAudioSink(videoPtsMsProvider = { error("Direct must never wait for video") })
        sink.outputFactory = { output }
        sink.startDirect("one")
        val stream = requireNotNull(sink.direct)
        val packet = ByteArray(1920) { (it % 101).toByte() }
        stream.write(packet, 1_000)
        assertNull(sink.directPositionMs())
        output.playbackHead = 480
        stream.write(packet, 1_010)
        assertArrayEquals(packet + packet, output.captured.toByteArray())
        assertTrue(requireNotNull(sink.directPositionMs()) in 1_010L..1_020L)
        sink.setMuted(true)
        assertTrue(output.muted)
        assertNull(sink.directPositionMs())
        sink.setMuted(false)
        sink.stopDirect()
        stream.write(packet, 1_020)
        assertEquals(packet.size * 2, output.captured.size())
        assertNull(sink.directPositionMs())
        assertTrue(output.stopped)
    }

    @Test fun directClockUsesPlayedFramesNotQueuedBytesAndExpiresWhenInputStops() {
        val clock = DirectAudioClock()
        clock.accepted(1_000, 1_920, 1_920, 240, 0)
        assertEquals(1_005L, clock.positionMs(0))
        assertEquals(1_010L, clock.positionMs(20_000_000))
        assertNull(clock.positionMs(300_000_000))
        clock.accepted(1_010, 1_920, 1_920, 100_000, 300_000_000)
        assertNull(clock.positionMs(300_000_000))
    }

    @Test fun queuedTimestampJumpMustNotAdvancePlaybackUntilHeadReachesThatPacket() {
        val clock = DirectAudioClock()
        clock.accepted(100, 1920, 1920, 240, 0)
        clock.accepted(600, 1920, 1920, 240, 1_000_000)
        assertEquals(106L, clock.positionMs(1_000_000))
        clock.accepted(610, 1920, 1920, 240, 201_000_000)
        assertNull(clock.positionMs(201_000_000))
        clock.accepted(620, 1920, 1920, 720, 202_000_000)
        assertEquals(605L, clock.positionMs(202_000_000))
    }

    @Test fun pendingHardwareTimeExpiresAcrossGapsAndTracksCatchUpSpeed() {
        val clock = DirectAudioClock()
        clock.accepted(1_000, 19_200, 19_200, 480, 0L, speed = 1.10f)
        assertEquals(90, clock.remainingMs(0L))
        assertEquals(35, clock.remainingMs(50_000_000L))
        assertEquals(1_065L, clock.positionMs(50_000_000L))
        assertEquals(0, clock.remainingMs(500_000_000L))
        assertNull(clock.positionMs(500_000_000L))
    }

    @Test fun bridgeResetsAudioOnDisableGraceReplacementAndEndButNotVideoModeChange() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val sink = LowLatencyAudioSink()
        val outputs = mutableListOf<Output>()
        sink.outputFactory = { Output().also { outputs.add(it) } }
        val decoder = LowLatencySurfaceDecoder()
        val bridge = QuickScreenCoreBridge(CastSessionCoordinator(QuickScreenConfig(), scope), decoder, sink)
        fun event(type: String, session: String, enabled: Boolean = true) {
            bridge.handleReceiverEventJson(
                """{"type":"$type","session_id":"$session","audio_enabled":$enabled,"enabled":$enabled}"""
            )
        }
        try {
            event("session_started", "1", false)
            assertNull(sink.direct)
            event("audio_changed", "1")
            val first = requireNotNull(sink.direct)
            event("mode_switched", "1")
            event("audio_changed", "stale", false)
            assertSame(first, sink.direct)
            event("audio_changed", "1", false)
            assertNull(sink.direct)
            event("audio_changed", "1")
            val next = requireNotNull(sink.direct)
            assertNotSame(first, next)
            event("grace_started", "1")
            assertNull(sink.direct)
            event("session_resumed", "1")
            val resumed = requireNotNull(sink.direct)
            event("session_started", "2")
            val active = requireNotNull(sink.direct)
            event("session_ended", "1")
            assertSame(active, sink.direct)
            listOf(first, next, resumed).forEach { it.write(ByteArray(1920), 250) }
            assertTrue(outputs.all { it.captured.size() == 0 })
            active.write(ByteArray(1920), 500)
            assertEquals(1920, outputs.last().captured.size())
            event("session_ended", "2")
            assertTrue(outputs.all { it.stopped })
            assertNull(sink.direct)
            sink.start(44_100)
            bridge.stopReceiver()
            assertTrue(sink.isStarted)
        } finally {
            sink.stop()
            scope.cancel()
        }
    }
}
