package com.quickscreen.tv.media

import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaFormat
import android.view.Surface
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

class LowLatencySurfaceDecoderTest {
    @Test fun mirrorBurstSchedulesEarlyPicturesAndRebasesAfterIdle() {
        val codec = RecordingDecoderCodec(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.ready.addAll(listOf(1, 2, 3, 50))
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { codec }
            mirrorSessionActive = { true }
        }
        try {
            decoder.configureAndStart(Surface(SurfaceTexture(0)), codec.mimeType, 3840, 2160)
            val deadline = System.nanoTime() + 1_000_000_000L
            while (codec.outputs.size < 4 && System.nanoTime() < deadline) Thread.sleep(5)
            assertEquals(listOf(1, 2, 3, 50), codec.outputs.filter { it.second }.map { it.first })
            assertTrue(codec.scheduledMs.getValue(2) in 10L..50L)
            assertTrue(codec.scheduledMs.getValue(3) in 10L..90L)
            assertTrue(codec.scheduledMs.getValue(50) <= 2L)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test fun directCatchesUpToAudioButAlwaysShowsLastDesktopFrame() {
        val codec = RecordingDecoderCodec(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.ready.addAll(1..9)
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { codec }
            directAudioPositionMs = { 870L }
        }
        try {
            decoder.configureAndStart(Surface(SurfaceTexture(0)), codec.mimeType, 1920, 1080)
            val deadline = System.nanoTime() + 1_000_000_000L
            while (codec.outputs.size < 9 && System.nanoTime() < deadline) Thread.sleep(5)
            assertEquals(listOf(1, 9), codec.outputs.filter { it.second }.map { it.first })
            assertEquals(450L, decoder.lastRenderedVideoPtsMs)
            assertEquals(420L, decoder.directAudioAheadMs())
            assertNull(decoder.directAudioAheadMs(System.nanoTime() + 600_000_000L))
            decoder.clearCachedCsd()
            assertNull(decoder.directAudioAheadMs())
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test fun earlyDirectVideoUsesBoundedSurfaceSchedulingAndUnrelatedClocksDoNotDelay() {
        val codec = RecordingDecoderCodec(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.ready.addAll(listOf(1, 2, 3, 50))
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { codec }
            directAudioPositionMs = { 85L }
        }
        try {
            decoder.configureAndStart(Surface(SurfaceTexture(0)), codec.mimeType, 1920, 1080)
            val deadline = System.nanoTime() + 1_000_000_000L
            while (codec.outputs.size < 4 && System.nanoTime() < deadline) Thread.sleep(5)
            assertEquals(listOf(1, 2, 3, 50), codec.outputs.filter { it.second }.map { it.first })
            assertTrue(codec.scheduledMs.getValue(2) in 10..15)
            assertTrue(codec.scheduledMs.getValue(3) in 35..40)
            assertTrue(codec.scheduledMs.getValue(50) <= 0)
            assertNull(decoder.directAudioAheadMs())
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test fun rendersFirstAndMostRecentWhenDecodedFramesBackUp() {
        val codec = RecordingDecoderCodec(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.ready.addAll(listOf(1, 2, 3, 4))
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { codec }
        }
        try {
            decoder.configureAndStart(Surface(SurfaceTexture(0)), codec.mimeType, 3840, 2160)
            val deadline = System.nanoTime() + 1_000_000_000L
            while (codec.outputs.size < 4 && System.nanoTime() < deadline) Thread.sleep(5)
            assertEquals(listOf(1 to true, 2 to false, 3 to false, 4 to true), codec.outputs.toList())
            assertEquals(200L, decoder.lastRenderedVideoPtsMs)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test fun debugDisplaySampleUsesFramePtsAndPlatformTimestamp() {
        val timing = DisplayTiming()
        timing.arrive(42, 31000, 1_000_000)
        timing.queue(31000, 2_000_000)
        timing.release(31000, 6_000_000)
        val stats = SurfaceDecoderStats(decoderName = "not for export")
        assertFalse(timing.snapshot(stats, 7_000_000).toString().contains("surface_us"))
        timing.rendered(31000, 9_000_000, 10_500_000)
        val report = timing.snapshot(stats, 11_000_000)
        val frame = report["frame"] as kotlinx.serialization.json.JsonObject
        assertEquals("42", frame["frame_id"].toString())
        assertEquals("31", frame["pts_ms"].toString())
        assertEquals("1000", frame["input_wait_us"].toString())
        assertEquals("4000", frame["decode_us"].toString())
        assertEquals("1500", frame["callback_us"].toString())
        assertEquals("3000", frame["surface_us"].toString())
        assertEquals("10000", frame["age_us"].toString())
        assertFalse(report.toString().contains("not for export"))
        timing.reset()
        assertFalse(timing.snapshot(stats).containsKey("frame"))
    }


    @Test fun keyframeSurvivesLaterFramesAndExpires() {
        val tracker = DisplayTiming()
        val stats = SurfaceDecoderStats()
        tracker.arrive(7, 1000, 1000, keyframe = true)
        tracker.queue(1000, 2000)
        tracker.release(1000, 3000)
        tracker.arrive(8, 2000, 4000)
        tracker.queue(2000, 5000)
        tracker.release(2000, 6000)
        tracker.rendered(2000, 8000)
        tracker.rendered(1000, 7000)
        val snap = tracker.snapshot(stats, 10000)
        fun id(k: String) = (snap[k] as kotlinx.serialization.json.JsonObject)["frame_id"].toString()
        assertEquals("7", id("keyframe"))
        assertEquals("8", id("frame"))
        assertFalse(tracker.snapshot(stats, 4_000_000_000).containsKey("keyframe"))
        tracker.reset()
        assertFalse(tracker.snapshot(stats, 12000).containsKey("keyframe"))
    }

    private data class QueuedFrame(
        val data: ByteArray,
        val ptsUs: Long,
        val flags: Int,
    )

    private class RecordingDecoderCodec(
        val mimeType: String,
        private val spec: VideoCodecSpec = VideoCodecSpec(),
        var failedDequeueAttemptsRemaining: Int = 0,
    ) : DecoderCodec {
        val ready = java.util.concurrent.ConcurrentLinkedQueue<Int>()
        val outputs = java.util.concurrent.CopyOnWriteArrayList<Pair<Int, Boolean>>()
        val scheduledMs = java.util.concurrent.ConcurrentHashMap<Int, Long>()
        val queued = mutableListOf<QueuedFrame>()
        val configureEnhancedFlags = mutableListOf<Boolean>()
        val configuredFormats = mutableListOf<MediaFormat>()
        private val inputBuffer = ByteBuffer.allocate(4096)
        @Volatile var started: Boolean = false
        @Volatile var released: Boolean = false

        override fun querySpec(mimeType: String): VideoCodecSpec = spec

        override fun configure(format: MediaFormat, surface: Surface, enhanced: Boolean) {
            configureEnhancedFlags += enhanced
            configuredFormats += format
        }

        override fun start() {
            started = true
        }

        override fun stop() {
            started = false
        }

        override fun release() {
            started = false
            released = true
        }

        override fun dequeueInputBuffer(timeoutUs: Long): Int {
            if (failedDequeueAttemptsRemaining > 0) {
                failedDequeueAttemptsRemaining -= 1
                return MediaCodec.INFO_TRY_AGAIN_LATER
            }
            return 0
        }
        override fun getInputBuffer(index: Int): ByteBuffer = inputBuffer
        override fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int) {
            val copy = ByteArray(size)
            inputBuffer.position(offset)
            inputBuffer.get(copy, 0, size)
            queued += QueuedFrame(copy, presentationTimeUs, flags)
        }

        override fun dequeueOutputBuffer(info: MediaCodec.BufferInfo, timeoutUs: Long): Int {
            ready.poll()?.let { index ->
                info.presentationTimeUs = index * 50_000L
                info.flags = 0
                return index
            }
            Thread.sleep(25L)
            return MediaCodec.INFO_TRY_AGAIN_LATER
        }

        override fun releaseOutputBuffer(index: Int, render: Boolean) { outputs.add(index to render) }
        override fun releaseOutputBufferAtTime(index: Int, renderTimestampNs: Long) {
            scheduledMs[index] = (renderTimestampNs - System.nanoTime()) / 1_000_000L
            releaseOutputBuffer(index, true)
        }
        override val outputFormat: MediaFormat = MediaFormat()
    }

    @Test
    fun cachesAndReplaysPreSurfaceCsdAndInitialKeyframeOnce() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF.toByte(), 0x01)

            // Early format callback arrives before SurfaceView mounts
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1179, 2556)

            // CSD and first IDR arrive while Surface is still null
            decoder.submitAnnexBFrame(
                nalBytes = csd,
                ptsUs = 0L,
                isCodecConfig = true,
                isKeyFrame = false,
                mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC,
            )
            decoder.submitAnnexBFrame(
                nalBytes = idr,
                ptsUs = 123_456L,
                isCodecConfig = false,
                isKeyFrame = true,
                mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC,
            )

            // Duplicate pre-Surface updateStreamFormat with same format must NOT wipe cached CSD/IDR
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1179, 2556)
            assertTrue(created.isEmpty())

            // Surface mounts -> configures HEVC codec and replays CSD then IDR with original PTS
            val surface = Surface(SurfaceTexture(0))
            decoder.configureAndStart(
                surface = surface,
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1179,
                height = 2556,
            )

            assertEquals(1, created.size)
            assertEquals(MediaFormat.MIMETYPE_VIDEO_HEVC, created[0].mimeType)
            assertEquals(2, created[0].queued.size)
            assertArrayEquals(csd, created[0].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[0].queued[0].flags)
            assertArrayEquals(idr, created[0].queued[1].data)
            assertEquals(123_456L, created[0].queued[1].ptsUs)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[0].queued[1].flags)

            // Subsequent reconfigure on a new surface replays CSD only (cached keyframe was consumed)
            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(1)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1179,
                height = 2556,
            )
            assertEquals(2, created.size)
            assertEquals(1, created[1].queued.size)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[1].queued[0].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun autoReconfiguresFromAvcToHevcWhenMimeHintChanges() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 1920,
                height = 1080,
            )
            assertEquals(1, created.size)
            assertEquals(MediaFormat.MIMETYPE_VIDEO_AVC, created[0].mimeType)

            val hevcCsd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val hevcIdr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAA.toByte(), 0xBB.toByte())

            // HEVC CSD triggers automatic AVC -> HEVC reconfiguration and replays CSD exactly once
            decoder.submitAnnexBFrame(
                nalBytes = hevcCsd,
                ptsUs = 0L,
                isCodecConfig = true,
                isKeyFrame = false,
                mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC,
            )
            assertEquals(2, created.size)
            assertTrue(created[0].released)
            assertEquals(MediaFormat.MIMETYPE_VIDEO_HEVC, created[1].mimeType)
            assertTrue(created[1].started)
            assertEquals(1, created[1].queued.size)
            assertArrayEquals(hevcCsd, created[1].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[1].queued[0].flags)

            // Following HEVC IDR is queued onto the active HEVC decoder without redundant reconfigure
            decoder.submitAnnexBFrame(
                nalBytes = hevcIdr,
                ptsUs = 33_333L,
                isCodecConfig = false,
                isKeyFrame = true,
                mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC,
            )
            assertEquals(2, created.size)
            assertEquals(2, created[1].queued.size)
            assertArrayEquals(hevcIdr, created[1].queued[1].data)
            assertEquals(33_333L, created[1].queued[1].ptsUs)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[1].queued[1].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun airPlayMirrorGeometryHintPreservesRunningCodecFirstFrameAndContinuesDecodingPFrames() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val firstFrameEvents = mutableListOf<Boolean>()
        val decoder = LowLatencySurfaceDecoder(
            onFirstFrameRendered = { firstFrameEvents += it },
            surfaceValidator = { true },
        ).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(
                    mimeType = mime,
                    spec = VideoCodecSpec(supportsAdaptivePlayback = true),
                ).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAA.toByte(), 0x01)
            val pFrame1 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x11, 0x22)
            val pFrame2 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x33, 0x44)

            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 886,
                height = 1920,
            )
            assertEquals(1, created.size)

            decoder.submitAnnexBFrame(csd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            decoder.submitAnnexBFrame(idr, ptsUs = 16_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            decoder.notifyFrameRenderedForTest(16L)
            assertTrue(decoder.hasRenderedFirstFrame)
            assertEquals(listOf(true), firstFrameEvents)

            // Geometry hint (e.g. from Compose LaunchedEffect or portrait <-> landscape rotation)
            // MUST NOT tear down running MediaCodec or clear first-frame state.
            decoder.notifyStreamGeometryHint(MediaFormat.MIMETYPE_VIDEO_HEVC, 1920, 886)

            assertEquals(1, created.size)
            assertFalse(created[0].released)
            assertTrue(created[0].started)
            assertTrue(decoder.hasRenderedFirstFrame)
            assertEquals(listOf(true), firstFrameEvents)

            // Subsequent P-frames keep decoding directly on the same running codec!
            decoder.submitAnnexBFrame(pFrame1, ptsUs = 32_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            decoder.submitAnnexBFrame(pFrame2, ptsUs = 48_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)

            assertEquals(4, created[0].queued.size)
            assertArrayEquals(pFrame1, created[0].queued[2].data)
            assertEquals(0, created[0].queued[2].flags)
            assertArrayEquals(pFrame2, created[0].queued[3].data)
            assertEquals(0, created[0].queued[3].flags)

            // Recovery restarts codec on preserved surface with cached CSD + last replayable keyframe
            assertTrue(decoder.requestAirPlayMirrorRecovery())
            assertEquals(2, created.size)
            assertTrue(created[0].released)
            assertEquals(2, created[1].queued.size)
            assertArrayEquals(csd, created[1].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[1].queued[0].flags)
            assertArrayEquals(idr, created[1].queued[1].data)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[1].queued[1].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun dropsOrphanPFramesBeforeKeyframeAndAutoReplaysCsdOnFirstKeyframe() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                // Simulate initial OMX gralloc allocation returning INFO_TRY_AGAIN_LATER for 25 attempts during configureAndStart
                RecordingDecoderCodec(
                    mimeType = mime,
                    failedDequeueAttemptsRemaining = 25,
                ).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val orphanP = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x55, 0x66)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0x77, 0x88.toByte())
            val normalP = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x99.toByte(), 0xAA.toByte())

            // Pre-surface CSD cached
            decoder.submitAnnexBFrame(csd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)

            // Surface mounts; initial CSD replay exhausts all 5 retry attempts so activeCodecHasCsd remains false
            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 886,
                height = 1920,
            )
            assertEquals(1, created.size)
            assertTrue(created[0].queued.isEmpty())

            // Orphan P-frame before any keyframe MUST be dropped cleanly (never queued to MtkOmxVdec)
            decoder.submitAnnexBFrame(orphanP, ptsUs = 16_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertTrue(created[0].queued.isEmpty())

            // First keyframe auto-replays cached CSD first, then queues keyframe
            decoder.submitAnnexBFrame(idr, ptsUs = 32_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertEquals(2, created[0].queued.size)
            assertArrayEquals(csd, created[0].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[0].queued[0].flags)
            assertArrayEquals(idr, created[0].queued[1].data)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[0].queued[1].flags)

            // Subsequent P-frame now queues normally
            decoder.submitAnnexBFrame(normalP, ptsUs = 48_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertEquals(3, created[0].queued.size)
            assertArrayEquals(normalP, created[0].queued[2].data)
            assertEquals(0, created[0].queued[2].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun preCachedTargetMimeCsdSurvivesMimeSwitchFromAvcToHevc() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            val hevcCsd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val hevcIdr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xBE.toByte(), 0xEF.toByte())

            // Decoder initially defaulted to AVC before Surface mounts
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 1920, 1080)

            // HEVC CSD and IDR arrive before Surface mounts (cached with target MIME = HEVC)
            decoder.submitAnnexBFrame(hevcCsd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            decoder.submitAnnexBFrame(hevcIdr, ptsUs = 25_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)

            // MIME switches from AVC -> HEVC via geometry hint and updateStreamFormat; cached HEVC CSD & IDR MUST survive
            decoder.notifyStreamGeometryHint(MediaFormat.MIMETYPE_VIDEO_HEVC, 886, 1920)
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 886, 1920)

            // Surface mounts with HEVC -> replays surviving HEVC CSD and HEVC IDR!
            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 886,
                height = 1920,
            )
            assertEquals(1, created.size)
            assertEquals(MediaFormat.MIMETYPE_VIDEO_HEVC, created[0].mimeType)
            assertEquals(2, created[0].queued.size)
            assertArrayEquals(hevcCsd, created[0].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[0].queued[0].flags)
            assertArrayEquals(hevcIdr, created[0].queued[1].data)
            assertEquals(25_000L, created[0].queued[1].ptsUs)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[0].queued[1].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun retriesTransientInputBackpressureForPFramesAndRequestsPliOnlyWhenExhausted() {
        val created = mutableListOf<RecordingDecoderCodec>()
        var pliRequests = 0
        val decoder = LowLatencySurfaceDecoder(
            surfaceValidator = { true },
            onPliRequested = { pliRequests += 1 },
        ).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0x10, 0x20)
            val pFrame1 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x30, 0x40)
            val pFrame2 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0x50, 0x60)

            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1920,
                height = 1080,
            )
            assertEquals(1, created.size)
            val codec = created[0]

            decoder.submitAnnexBFrame(csd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            decoder.submitAnnexBFrame(idr, ptsUs = 16_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertEquals(2, codec.queued.size)
            assertEquals(0, pliRequests)

            // Transient -1 burst (12 attempts < 20 max for P-frames) must retry and queue P-frame without PLI
            codec.failedDequeueAttemptsRemaining = 12
            decoder.submitAnnexBFrame(pFrame1, ptsUs = 32_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertEquals(0, codec.failedDequeueAttemptsRemaining)
            assertEquals(3, codec.queued.size)
            assertArrayEquals(pFrame1, codec.queued[2].data)
            assertEquals(0, pliRequests)

            // Exhausting all 20 retries on a P-frame drops it and fires onPliRequested once
            codec.failedDequeueAttemptsRemaining = 25
            decoder.submitAnnexBFrame(pFrame2, ptsUs = 48_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC)
            assertEquals(5, codec.failedDequeueAttemptsRemaining)
            assertEquals(3, codec.queued.size)
            assertEquals(1, pliRequests)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun buildVideoFormatOmitsMaxDimensionsAndPreApi30VendorKeys() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(
                    mimeType = mime,
                    spec = VideoCodecSpec(supportsAdaptivePlayback = true, supportsLowLatency = false),
                ).also { created += it }
            }
        }
        try {
            val avcFmt = decoder.buildVideoFormat(
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 742,
                height = 1080,
                enhanced = true,
                supportsLowLatency = false,
            )
            assertFalse(avcFmt.containsKey(MediaFormat.KEY_MAX_WIDTH))
            assertFalse(avcFmt.containsKey(MediaFormat.KEY_MAX_HEIGHT))
            assertFalse(avcFmt.containsKey(MediaFormat.KEY_PRIORITY))
            assertFalse(avcFmt.containsKey("vendor.qti-ext-dec-low-latency.enable"))
            assertFalse(avcFmt.containsKey("vendor.amlogic.low-latency"))
            assertFalse(avcFmt.containsKey("vendor.rk.low-latency"))

            val hevcFmt = decoder.buildVideoFormat(
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 886,
                height = 1920,
                enhanced = true,
                supportsLowLatency = false,
            )
            assertFalse(hevcFmt.containsKey(MediaFormat.KEY_MAX_WIDTH))
            assertFalse(hevcFmt.containsKey(MediaFormat.KEY_MAX_HEIGHT))
            assertFalse(hevcFmt.containsKey(MediaFormat.KEY_PRIORITY))

            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 742,
                height = 1080,
            )
            assertEquals(1, created.size)
            assertTrue(created[0].started)
            assertEquals(1, created[0].configuredFormats.size)
            assertFalse(created[0].configuredFormats[0].containsKey(MediaFormat.KEY_MAX_WIDTH))
            assertFalse(created[0].configuredFormats[0].containsKey(MediaFormat.KEY_MAX_HEIGHT))
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun replaysPreSurfaceGopInOrderWithoutDroppingInitialPFrames() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x84.toByte(), 0x01)
            val p1 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x41, 0x9A.toByte(), 0x11, 0x22)
            val p2 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x41, 0x9A.toByte(), 0x33, 0x44)

            decoder.submitAnnexBFrame(csd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            decoder.submitAnnexBFrame(idr, ptsUs = 16_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            decoder.submitAnnexBFrame(p1, ptsUs = 32_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            decoder.submitAnnexBFrame(p2, ptsUs = 48_000L, isCodecConfig = false, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            assertTrue(created.isEmpty())

            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 742,
                height = 1080,
            )
            assertEquals(1, created.size)
            assertEquals(4, created[0].queued.size)
            assertArrayEquals(csd, created[0].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[0].queued[0].flags)
            assertArrayEquals(idr, created[0].queued[1].data)
            assertEquals(16_000L, created[0].queued[1].ptsUs)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[0].queued[1].flags)
            assertArrayEquals(p1, created[0].queued[2].data)
            assertEquals(32_000L, created[0].queued[2].ptsUs)
            assertEquals(0, created[0].queued[2].flags)
            assertArrayEquals(p2, created[0].queued[3].data)
            assertEquals(48_000L, created[0].queued[3].ptsUs)
            assertEquals(0, created[0].queued[3].flags)

            // Second configureAndStart on a new Surface replays only CSD
            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(1)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 742,
                height = 1080,
            )
            assertEquals(2, created.size)
            assertEquals(1, created[1].queued.size)
            assertArrayEquals(csd, created[1].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[1].queued[0].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun autoRecoversWedgedCodecWithBaselineFormatAfterConsecutiveInputTimeouts() {
        val created = mutableListOf<RecordingDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { mime ->
                RecordingDecoderCodec(mime).also { created += it }
            }
        }
        try {
            val csd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E)
            val idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x84.toByte(), 0x01)
            val pFrame = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x41, 0x9A.toByte(), 0x55, 0x66)

            decoder.configureAndStart(
                surface = Surface(SurfaceTexture(0)),
                mimeType = MediaFormat.MIMETYPE_VIDEO_AVC,
                width = 742,
                height = 1080,
            )
            assertEquals(1, created.size)
            assertEquals(listOf(true), created[0].configureEnhancedFlags)

            decoder.submitAnnexBFrame(csd, ptsUs = 0L, isCodecConfig = true, isKeyFrame = false, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            decoder.submitAnnexBFrame(idr, ptsUs = 16_000L, isCodecConfig = false, isKeyFrame = true, mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC)
            assertEquals(2, created[0].queued.size)

            // Wedge codec #1 so dequeueInputBuffer permanently times out
            created[0].failedDequeueAttemptsRemaining = Int.MAX_VALUE
            for (i in 1..8) {
                decoder.submitAnnexBFrame(
                    nalBytes = pFrame,
                    ptsUs = 16_000L * (i + 1),
                    isCodecConfig = false,
                    isKeyFrame = false,
                    mimeHint = MediaFormat.MIMETYPE_VIDEO_AVC,
                )
            }

            assertEquals(2, created.size)
            assertTrue(created[0].released)
            assertEquals(listOf(false), created[1].configureEnhancedFlags)
            assertTrue(created[1].started)
            assertEquals(2, created[1].queued.size)
            assertArrayEquals(csd, created[1].queued[0].data)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[1].queued[0].flags)
            assertArrayEquals(idr, created[1].queued[1].data)
            assertEquals(MediaCodec.BUFFER_FLAG_KEY_FRAME, created[1].queued[1].flags)
        } finally {
            decoder.release(clearCsd = true)
        }
    }
}
