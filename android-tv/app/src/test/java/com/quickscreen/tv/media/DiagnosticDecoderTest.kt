package com.quickscreen.tv.media

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class DiagnosticDecoderTest {
    private fun frame() = ByteBuffer.allocateDirect(64).apply {
        put(byteArrayOf(0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0x12, 0, 0, 1, 0x65, 0x27))
        flip()
    }

    private open class Codec : DiagnosticCodec {
        override val hardware = 1
        val outputs = ArrayDeque<Long>()
        var releases = 0
        var accept = true
        override fun submit(frame: ByteBuffer, ptsUs: Long): Boolean {
            if (accept) outputs.addLast(ptsUs)
            return accept
        }
        var holdFrames = 0
        var eosAttempts = 0
        var eosFailures = 0
        override var outputEnded = false
        override fun submitEndOfStream(): Boolean {
            if (++eosAttempts <= eosFailures) return false
            holdFrames = 0
            return true
        }
        override fun takeDecodedPts(): Long? =
            if (outputs.size > holdFrames) outputs.removeFirst() else null
        override fun close() { releases++ }
    }

    private var now = 100L
    private val codecs = mutableListOf<Codec>()
    private data class Report(val run: Long, val count: Int, val us: Long, val hardware: Int)
    private val reports = mutableListOf<Report>()
    private val decoder = DiagnosticDecoder({ Codec().also(codecs::add) }, { now }) { id, count, us, hw ->
        reports.add(Report(id, count, us, hw))
    }

    @Test fun acceptsMixedAnnexBPrefixesWithoutConsumingTheFrame() {
        val input = frame()
        val config = checkNotNull(avcConfig(input))
        assertEquals(0, input.position())
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x67, 0x42), config.sps.array())
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x68, 0x12), config.pps.array())
        assertNull(avcConfig(ByteBuffer.wrap(byteArrayOf(0, 0, 1, 0x67, 0, 0, 1))))
    }

    @Test fun onlyReportsUniqueDecodedFramesForAnAcceptedInput() {
        decoder.frame(-2, ByteBuffer.wrap(byteArrayOf(0, 0, 1, 0x41)))
        assertTrue(codecs.isEmpty())
        decoder.frame(-2, frame())
        assertTrue(reports.isEmpty())
        val codec = codecs.single()
        codec.outputs.addAll(listOf(100, 999))
        now += 75
        decoder.tick()
        decoder.frame(-2, frame())
        now += 25
        codec.accept = false
        decoder.frame(-2, frame())
        decoder.tick()
        assertEquals(listOf(Report(-2, 1, 75, 1), Report(-2, 2, 100, 1)), reports)
    }

    @Test fun changingRunsAndCancellationDiscardPendingOutputsAndReleaseExactlyOnce() {
        decoder.frame(123, frame())
        decoder.frame(345, frame())
        assertEquals(1, codecs.first().releases)
        now += 100
        decoder.tick()
        decoder.close()
        decoder.close()
        assertEquals(1, codecs.last().releases)
        assertEquals(listOf(Report(345, 1, 100, 1)), reports)
    }

    @Test fun releasesOnIdleThenResumesWithCumulativeCounts() {
        decoder.frame(1, frame())
        now += 10
        decoder.tick()
        now += 1_499_989
        decoder.tick()
        assertEquals(0, codecs.single().releases)
        now++
        decoder.tick()
        assertEquals(1, codecs.single().releases)
        decoder.frame(1, frame())
        now += 12
        decoder.tick()
        assertEquals(2, codecs.size)
        assertEquals(Report(1, 2, 22, 1), reports.last())
    }

    @Test fun cancellationDuringOutputAndImmediateRestartDoNotOverlapOrReportStaleSamples() {
        val inOutput = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val reported = CountDownLatch(1)
        val released = CountDownLatch(2)
        val calls = CopyOnWriteArrayList<String>()
        val active = AtomicInteger()
        val nextRun = AtomicInteger(1)
        val worker = DiagnosticDecodeWorker(
            poll = { buffer, id ->
                val next = nextRun.getAndSet(0)
                if (next == 0) 0 else {
                    id[0] = next.toLong()
                    buffer.put(frame())
                    buffer.position()
                }
            },
            report = { id, _, _, _ ->
                calls.add("report $id")
                reported.countDown()
            },
            decoderFactory = { report ->
                DiagnosticDecoder(create = {
                    val instance = active.incrementAndGet()
                    calls.add("open $instance")
                    object : Codec() {
                        override fun takeDecodedPts(): Long? {
                            if (instance == 1 && outputs.isNotEmpty()) {
                                inOutput.countDown()
                                resume.await(3, TimeUnit.SECONDS)
                            }
                            return super.takeDecodedPts()
                        }

                        override fun close() {
                            calls.add("close $instance")
                            released.countDown()
                        }
                    }
                }, report = report)
            },
        )
        try {
            worker.enable(true)
            assertTrue(inOutput.await(2, TimeUnit.SECONDS))
            worker.enable(false)
            nextRun.set(2)
            worker.enable(true)
            resume.countDown()
            assertTrue(reported.await(2, TimeUnit.SECONDS))
            worker.enable(false)
            assertTrue(released.await(2, TimeUnit.SECONDS))
        } finally {
            resume.countDown()
            worker.close()
        }
        assertEquals(listOf("open 1", "close 1", "open 2", "report 2", "close 2"), calls.toList())
    }

    @Test fun drainsTwoReorderedTailFramesExactlyOnceDespiteRepeatedEndSignals() {
        decoder.frame(1, frame())
        val codec = codecs.single()
        codec.holdFrames = 2
        codec.eosFailures = 1
        repeat(59) {
            now += 33_333
            decoder.frame(1, frame())
        }
        now += 33_333
        decoder.tick()
        assertEquals(58, reports.last().count)
        decoder.finish(99)
        assertEquals(0, codec.eosAttempts)
        decoder.finish(1)
        assertEquals(1, codec.eosAttempts)
        assertEquals(0, codec.releases)
        repeat(5) { decoder.finish(1) }
        decoder.frame(1, frame())
        assertEquals(2, codec.eosAttempts)
        assertEquals(60, reports.last().count)
        assertEquals(1, codec.releases)
        decoder.frame(2, frame())
        decoder.finish(2)
        assertEquals(1, codecs.last().eosAttempts)
        assertEquals(Report(2, 1, 0, 1), reports.last())
    }

    @Test fun queuedEndWaitsForDelayedOutputWithoutResubmittingOrCountingEmptyEos() {
        decoder.frame(8, frame())
        val codec = codecs.single()
        val delayed = codec.outputs.removeFirst()
        repeat(3) { decoder.finish(8) }
        assertEquals(1, codec.eosAttempts)
        assertEquals(0, codec.releases)
        assertTrue(reports.isEmpty())
        now += 100
        codec.outputs.addLast(delayed)
        decoder.tick()
        assertEquals(listOf(Report(8, 1, 100, 1)), reports)
        assertEquals(1, codec.releases)
        decoder.frame(9, frame())
        val empty = codecs.last()
        empty.outputs.clear()
        decoder.finish(9)
        empty.outputEnded = true
        decoder.tick()
        assertEquals(1, empty.releases)
        assertEquals(1, reports.size)
    }

    @Test fun workerDistinguishesInputCompleteFromCancellation() {
        val next = AtomicInteger(0)
        val reported = CountDownLatch(1)
        val released = CountDownLatch(1)
        val codec = object : Codec() {
            override fun close() {
                super.close()
                released.countDown()
            }
        }.apply { holdFrames = 2 }
        val worker = DiagnosticDecodeWorker(
            poll = { buffer, id ->
                id[0] = 47
                when (next.getAndIncrement()) {
                    0 -> buffer.put(frame()).position()
                    1 -> -3
                    else -> -1
                }
            },
            report = { id, count, _, _ -> if (id == 47L && count == 1) reported.countDown() },
            decoderFactory = { DiagnosticDecoder({ codec }, report = it) },
        )
        worker.use {
            it.enable(true)
            assertTrue(reported.await(2, TimeUnit.SECONDS))
            assertTrue(released.await(2, TimeUnit.SECONDS))
        }
        assertEquals(1, codec.eosAttempts)
        assertEquals(1, codec.releases)
    }

    @Test fun cancellationImmediatelyDiscardsPendingFramesWithoutSendingEos() {
        decoder.frame(5, frame())
        decoder.close()
        decoder.finish(5)
        assertEquals(0, codecs.single().eosAttempts)
        assertEquals(1, codecs.single().releases)
        assertTrue(reports.isEmpty())
    }

    @Test fun legacyCodecNamesNeverAssumeHardware() {
        assertEquals(0, legacyAvcHardware("OMX.google.h264.decoder"))
        assertEquals(0, legacyAvcHardware("c2.android.avc.decoder"))
        assertEquals(-1, legacyAvcHardware("OMX.MTK.VIDEO.DECODER.AVC"))
        assertEquals(-1, legacyAvcHardware("c2.vendor.avc.decoder"))
        assertEquals(-1, legacyAvcHardware(""))
    }

    @Test fun unsupportedCodecFailsClosedUntilANewRun() {
        var attempts = 0
        val unsupported = DiagnosticDecoder({
            attempts++
            throw IllegalStateException()
        }, { now }) { _, _, _, _ -> error("Must not report a successful decode") }
        repeat(3) { unsupported.frame(1, frame()) }
        unsupported.tick()
        unsupported.frame(2, frame())
        assertEquals(2, attempts)
    }
}
