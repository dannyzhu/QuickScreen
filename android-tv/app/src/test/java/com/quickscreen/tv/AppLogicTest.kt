package com.quickscreen.tv

import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaFormat
import android.view.Surface
import com.quickscreen.tv.airplay.QuickScreenCoreBridge
import com.quickscreen.tv.airplay.UxPlayBridge
import com.quickscreen.tv.config.ConfigBounds
import com.quickscreen.tv.config.DisplayConfig
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.RoomConfig
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.SessionAdmission
import com.quickscreen.tv.media.DecoderCodec
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import com.quickscreen.tv.media.VideoCodecSpec
import com.quickscreen.tv.media.alignVideoDimensions
import com.quickscreen.tv.media.resolveOutputDimensions
import com.quickscreen.tv.ui.ConnectTargetLines
import com.quickscreen.tv.ui.PixelShiftOffset
import com.quickscreen.tv.ui.QuickScreenUiState
import com.quickscreen.tv.ui.computeLissajousShift
import com.quickscreen.tv.ui.formatCertFingerprintBlocks
import com.quickscreen.tv.ui.resolveStandbyShiftOffsets
import com.quickscreen.tv.web.BrandStylePreview
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import java.nio.file.Files

class AppLogicTest {

    @Test
    fun parseDnsSdTxtWireParsesLengthPrefixedKeyValuePairs() {
        val out = ByteArrayOutputStream()
        for (entry in listOf("deviceid=AA:BB:CC:DD:EE:FF", "features=0x5A7FFEE6,0x400", "pk=deadbeef")) {
            val bytes = entry.toByteArray(StandardCharsets.UTF_8)
            out.write(bytes.size)
            out.write(bytes)
        }
        val parsed = UxPlayBridge.parseDnsSdTxtWire(out.toByteArray())
        assertEquals("AA:BB:CC:DD:EE:FF", parsed["deviceid"])
        assertEquals("0x5A7FFEE6,0x400", parsed["features"])
        assertEquals("deadbeef", parsed["pk"])
    }

    @Test
    fun uiStateFormatsTwoLineConnectTargetsWithAndWithoutQuickCode() {
        val withCode = QuickScreenUiState(
            lanIp = "192.168.1.88",
            directPort = 9870,
            quickCode = "A3K9Q2",
        )
        assertEquals(
            ConnectTargetLines(
                primary = "电脑快连码  A3K9Q2",
                secondary = "IP 地址  192.168.1.88:9870",
            ),
            withCode.connectTargetLines,
        )
        assertEquals("电脑快连码  A3K9Q2\nIP 地址  192.168.1.88:9870", withCode.connectTargetLabel)

        val ipFallback = QuickScreenUiState(
            lanIp = "10.20.30.40",
            directPort = 9875,
            quickCode = null,
        )
        assertEquals(
            ConnectTargetLines(
                primary = "电脑直连地址",
                secondary = "10.20.30.40:9875",
            ),
            ipFallback.connectTargetLines,
        )
        assertEquals("电脑直连地址\n10.20.30.40:9875", ipFallback.connectTargetLabel)

        val offline = QuickScreenUiState(lanIp = "", directPort = 9870, quickCode = "A3K9Q2")
        assertNull(offline.connectTargetLines)
        assertNull(offline.connectTargetLabel)
    }

    @Test
    fun uiStateResolvesEffectivePanelStyleFromConfigAndPreview() {
        val defaults = QuickScreenUiState().effectiveStyle
        assertEquals(ConfigBounds.PANEL_WIDTH_PCT_DEFAULT, defaults.panelWidthPct)
        assertEquals(ConfigBounds.PANEL_MARGIN_TOP_DEFAULT, defaults.panelMarginTopDp)
        assertEquals(ConfigBounds.PANEL_MARGIN_BOTTOM_DEFAULT, defaults.panelMarginBottomDp)
        assertEquals(ConfigBounds.PANEL_MARGIN_LEFT_DEFAULT, defaults.panelMarginLeftDp)
        assertEquals(ConfigBounds.PANEL_MARGIN_RIGHT_DEFAULT, defaults.panelMarginRightDp)
        assertEquals(ConfigBounds.PANEL_BG_OPACITY_DEFAULT, defaults.panelBgOpacityPct)
        assertEquals(ConfigBounds.QR_SIZE_DP_DEFAULT, defaults.qrSizeDp)
        assertTrue(defaults.qrShowText)

        val configured = QuickScreenUiState(
            config = QuickScreenConfig(
                display = DisplayConfig(
                    panelWidthPct = 44,
                    panelMarginTopDp = 16,
                    panelMarginBottomDp = 48,
                    panelMarginLeftDp = 12,
                    panelMarginRightDp = 28,
                    panelBgOpacityPct = 35,
                    qrSizeDp = 120,
                    qrShowText = false,
                ),
            ),
        )
        assertEquals(44, configured.effectiveStyle.panelWidthPct)
        assertEquals(16, configured.effectiveStyle.panelMarginTopDp)
        assertEquals(48, configured.effectiveStyle.panelMarginBottomDp)
        assertEquals(12, configured.effectiveStyle.panelMarginLeftDp)
        assertEquals(28, configured.effectiveStyle.panelMarginRightDp)
        assertEquals(35, configured.effectiveStyle.panelBgOpacityPct)
        assertEquals(120, configured.effectiveStyle.qrSizeDp)
        assertFalse(configured.effectiveStyle.qrShowText)

        val previewed = configured.copy(
            preview = BrandStylePreview(
                panelWidthPct = 52,
                panelMarginTopDp = 8,
                panelMarginBottomDp = 64,
                panelMarginLeftDp = 0,
                panelMarginRightDp = 72,
                panelBgOpacityPct = 0,
                qrSizeDp = 164,
                qrShowText = true,
            ),
        )
        assertEquals(52, previewed.effectiveStyle.panelWidthPct)
        assertEquals(8, previewed.effectiveStyle.panelMarginTopDp)
        assertEquals(64, previewed.effectiveStyle.panelMarginBottomDp)
        assertEquals(0, previewed.effectiveStyle.panelMarginLeftDp)
        assertEquals(72, previewed.effectiveStyle.panelMarginRightDp)
        assertEquals(0, previewed.effectiveStyle.panelBgOpacityPct)
        assertEquals(164, previewed.effectiveStyle.qrSizeDp)
        assertTrue(previewed.effectiveStyle.qrShowText)

        val compactQr = QuickScreenUiState(
            config = QuickScreenConfig(
                display = DisplayConfig(qrSizeDp = 24, qrShowText = false).clamped(),
            ),
        )
        assertEquals(24, compactQr.effectiveStyle.qrSizeDp)
        assertFalse(compactQr.effectiveStyle.qrShowText)

        val compactPreview = compactQr.copy(
            preview = BrandStylePreview(qrSizeDp = 24, qrShowText = false).clamped(),
        )
        assertEquals(24, compactPreview.effectiveStyle.qrSizeDp)
        assertFalse(compactPreview.effectiveStyle.qrShowText)
    }

    @Test
    fun uiStateResolvesLightDarkAutoThemeAndDiscoveryName() {
        val lightCfg = QuickScreenConfig(
            room = RoomConfig(roomName = "海棠厅", customBroadcastName = "展厅大屏"),
            display = DisplayConfig(cardTheme = "light"),
        )
        val lightState = QuickScreenUiState(config = lightCfg, sampledRightLuminance = 0.1f)
        assertTrue(lightState.useLightCardTheme)
        assertEquals("展厅大屏", lightState.resolvedDiscoveryName)

        val autoBright = QuickScreenUiState(
            config = QuickScreenConfig(display = DisplayConfig(cardTheme = "auto")),
            sampledRightLuminance = 0.75f,
        )
        assertTrue(autoBright.useLightCardTheme)

        val autoDark = QuickScreenUiState(
            config = QuickScreenConfig(display = DisplayConfig(cardTheme = "auto")),
            sampledRightLuminance = 0.25f,
        )
        assertFalse(autoDark.useLightCardTheme)
    }

    @Test
    fun lissajousShiftStaysWithinAmplitudeBounds() {
        for (tick in 0L..400L step 17L) {
            val shift = computeLissajousShift(tick, amplitudeDp = 3f)
            assertTrue(shift.xDp in -3.01f..3.01f)
            assertTrue(shift.yDp in -3.01f..3.01f)
        }
    }

    @Test
    fun standbyShiftOffsetsKeepWallpaperPinnedAndShiftOnlyForegroundOverlays() {
        val sampleShift = PixelShiftOffset(xDp = 3f, yDp = -2.5f)
        val enabled = resolveStandbyShiftOffsets(oledPixelShiftEnabled = true, pixelShift = sampleShift)
        assertEquals(PixelShiftOffset(0f, 0f), enabled.wallpaper)
        assertEquals(sampleShift, enabled.foreground)

        val disabled = resolveStandbyShiftOffsets(oledPixelShiftEnabled = false, pixelShift = sampleShift)
        assertEquals(PixelShiftOffset(0f, 0f), disabled.wallpaper)
        assertEquals(PixelShiftOffset(0f, 0f), disabled.foreground)
    }

    @Test
    fun coreBridgeEventJsonDrivesCoordinatorLifecycleAndIgnoresStaleSession() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val decoder = LowLatencySurfaceDecoder()
            val audioSink = LowLatencyAudioSink()
            val bridge = QuickScreenCoreBridge(coordinator, decoder, audioSink)

            bridge.handleReceiverEventJson(
                """{"type":"session_started","session_id":"sess-1","client_name":"Alice MacBook","selected_codec":"h264","mode":"mirror","width":2560,"height":1600,"fps":60,"audio_enabled":false}""",
            )
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
            assertEquals("Alice MacBook", coordinator.state.value.activeCaster)
            assertEquals("h264", coordinator.state.value.videoCodec)
            assertEquals(2560, coordinator.state.value.videoWidth)
            assertEquals(1600, coordinator.state.value.videoHeight)
            assertFalse(coordinator.state.value.audioEnabled)

            bridge.handleReceiverEventJson(
                """{"type":"mode_switched","session_id":"sess-1","mode":"app_window","width":1280,"height":900,"fps":60}""",
            )
            assertEquals("app_window", coordinator.state.value.activeMode)
            assertEquals(1280, coordinator.state.value.videoWidth)
            assertEquals(900, coordinator.state.value.videoHeight)

            // Stale session_ended for a different session_id must NOT disrupt sess-1
            bridge.handleReceiverEventJson(
                """{"type":"session_ended","session_id":"sess-old","reason":"stale"}""",
            )
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)

            bridge.handleReceiverEventJson(
                """{"type":"grace_started","session_id":"sess-1","grace_period_sec":12}""",
            )
            assertEquals(CastState.RECONNECT_GRACE, coordinator.state.value.state)
            assertEquals(12, coordinator.state.value.graceRemainingSec)

            bridge.handleReceiverEventJson(
                """{"type":"session_resumed","session_id":"sess-1"}""",
            )
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)

            bridge.handleReceiverEventJson(
                """{"type":"session_ended","session_id":"sess-1","reason":"client_bye"}""",
            )
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun coreBridgeChecksAdmissionBeforeTouchingMediaWhenLockedByAirPlay() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val lockedConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            )
            val coordinator = CastSessionCoordinator(lockedConfig, scope)
            val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true })
            val audioSink = LowLatencyAudioSink()
            val bridge = QuickScreenCoreBridge(coordinator, decoder, audioSink)

            var forceDisconnectCount = 0
            bridge.forceDisconnectHookForTest = {
                forceDisconnectCount += 1
                true
            }

            // Alice starts AirPlay mirroring and renders first frame at 1920x1080
            val airplayAdmission = coordinator.requestAirPlayMirror("Alice iPhone")
            assertTrue(airplayAdmission is SessionAdmission.Admitted)
            decoder.attachSurfaceForTest(allocateStubSurface())
            decoder.notifyFrameRenderedForTest(120L)
            assertEquals(1920 to 1080, decoder.videoSize.value)
            assertTrue(decoder.hasRenderedFirstFrame)

            // Bob sends an external Direct session_started with different resolution while locked
            bridge.handleReceiverEventJson(
                """{"type":"session_started","session_id":"qsd-bob","client_name":"Bob Mac","selected_codec":"h264","mode":"mirror","width":1280,"height":720,"fps":60,"audio_enabled":false}""",
            )

            // Must reject BEFORE touching decoder/audio and immediately force-disconnect Bob
            assertEquals(1, forceDisconnectCount)
            assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
            assertEquals("Alice iPhone", coordinator.state.value.activeCaster)
            assertTrue(decoder.hasRenderedFirstFrame)
            assertTrue(decoder.hasAttachedSurface)
            assertEquals(1920 to 1080, decoder.videoSize.value)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun decoderPreservesValidSurfaceAndReportsFirstFrameTransitions() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val observedTransitions = mutableListOf<Boolean>()
            var rebindAttempts = 0
            val decoder = LowLatencySurfaceDecoder(
                onFirstFrameRendered = { rendered ->
                    observedTransitions += rendered
                    coordinator.markFirstFrameRendered(rendered)
                },
                surfaceValidator = { true },
                codecFactory = {
                    rebindAttempts += 1
                    null
                },
            )
            val audioSink = LowLatencyAudioSink()
            val bridge = QuickScreenCoreBridge(coordinator, decoder, audioSink)

            decoder.attachSurfaceForTest(allocateStubSurface())
            assertTrue(decoder.hasAttachedSurface)
            assertFalse(decoder.hasRenderedFirstFrameFlow.value)

            bridge.handleReceiverEventJson(
                """{"type":"session_started","session_id":"sess-ff","client_name":"Mac Studio","selected_codec":"h265","mode":"mirror","width":1920,"height":1080,"fps":60,"audio_enabled":false}""",
            )
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
            assertFalse(coordinator.state.value.hasFirstFrame)
            assertEquals(1, rebindAttempts)

            // First decoded frame flips both decoder flow and coordinator snapshot
            decoder.notifyFrameRenderedForTest(33L)
            decoder.notifyFrameRenderedForTest(66L)
            assertTrue(decoder.hasRenderedFirstFrameFlow.value)
            assertTrue(coordinator.state.value.hasFirstFrame)
            assertEquals(listOf(true), observedTransitions)

            // Session end stops decoding while preserving mounted Surface for rapid handoffs
            bridge.handleReceiverEventJson(
                """{"type":"session_ended","session_id":"sess-ff","reason":"client_bye"}""",
            )
            assertEquals(CastState.IDLE, coordinator.state.value.state)
            assertTrue(decoder.hasAttachedSurface)
            assertFalse(decoder.hasRenderedFirstFrameFlow.value)
            assertFalse(coordinator.state.value.hasFirstFrame)
            assertEquals(listOf(true, false), observedTransitions)

            // Starting a second session with identical format rebinds MediaCodec on the preserved Surface!
            bridge.handleReceiverEventJson(
                """{"type":"session_started","session_id":"sess-ff-2","client_name":"Mac Studio 2","selected_codec":"h265","mode":"mirror","width":1920,"height":1080,"fps":60,"audio_enabled":false}""",
            )
            assertEquals(2, rebindAttempts)

            // Explicit full release drops Surface reference
            decoder.release(clearCsd = true)
            assertFalse(decoder.hasAttachedSurface)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun decoderDropsInvalidSurfaceOnStopDecodingPreservingSurface() {
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { false })
        decoder.attachSurfaceForTest(allocateStubSurface())
        assertTrue(decoder.hasAttachedSurface)

        decoder.stopDecodingPreservingSurface(clearCsd = true)
        assertFalse(decoder.hasAttachedSurface)
    }

    @Test
    fun formatCertFingerprintBlocksFormatsReadableFourCharGroups() {
        val sample = "122d8bafd07ac2c1aabbccdd00112233445566778899aabbccddeeff01234567"
        val formatted = formatCertFingerprintBlocks(sample)
        assertEquals(
            "122D 8BAF D07A C2C1 AABB CCDD 0011 2233\n4455 6677 8899 AABB CCDD EEFF 0123 4567",
            formatted,
        )
        assertNull(formatCertFingerprintBlocks("   "))
    }

    @Test
    fun alignVideoDimensionsEnforcesEvenTwoByTwoAndClamping() {
        val (w1, h1) = alignVideoDimensions(1728, 1117)
        assertEquals(0, w1 % 2)
        assertEquals(0, h1 % 2)
        assertEquals(1728, w1)
        assertEquals(1118, h1)

        val (w16, h16) = alignVideoDimensions(1728, 1117, widthAlignment = 16, heightAlignment = 16)
        assertEquals(0, w16 % 16)
        assertEquals(0, h16 % 16)
        assertEquals(1728, w16)
        assertEquals(1120, h16)

        assertEquals(64 to 64, alignVideoDimensions(10, 15))
        assertEquals(3840 to 2160, alignVideoDimensions(5000, 3001, maxWidth = 3840, maxHeight = 2160))
        assertEquals(4094 to 4094, alignVideoDimensions(4095, 4095, maxWidth = 4095, maxHeight = 4095))
    }

    @Test
    fun configureAndStartRecoversViaBaselineFallbackWhenEnhancedFormatFails() {
        val created = mutableListOf<FakeDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = {
                val codec = FakeDecoderCodec(failEnhanced = true, failBaseline = false)
                created += codec
                codec
            }
        }
        try {
            var surfaceReadyCalls = 0
            decoder.configureAndStart(
                surface = allocateStubSurface(),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1728,
                height = 1117,
                onSurfaceReady = { surfaceReadyCalls += 1 },
            )

            assertEquals(2, created.size)
            assertEquals(listOf(true), created[0].configureEnhancedFlags)
            assertTrue(created[0].released)
            assertFalse(created[0].started)

            assertEquals(listOf(false), created[1].configureEnhancedFlags)
            assertTrue(created[1].started)
            assertFalse(created[1].released)
            assertTrue(decoder.isRunning)
            assertEquals(1728 to 1118, decoder.videoSize.value)
            assertEquals(1, surfaceReadyCalls)

            // Same requested dimensions must NOT trigger a redundant reconfigure
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1728, 1117)
            assertEquals(2, created.size)

            // Switching format via updateStreamFormat also recovers through baseline fallback
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 1921, 1081)
            assertEquals(4, created.size)
            assertTrue(created[2].released)
            assertTrue(created[3].started)
            assertTrue(decoder.isRunning)
            assertEquals(1922 to 1082, decoder.videoSize.value)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun configureAndStartAndUpdateStreamFormatNeverThrowWhenAllAttemptsFail() {
        val created = mutableListOf<FakeDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = {
                val codec = FakeDecoderCodec(failEnhanced = true, failBaseline = true)
                created += codec
                codec
            }
        }
        try {
            var surfaceReadyCalls = 0
            decoder.configureAndStart(
                surface = allocateStubSurface(),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1728,
                height = 1117,
                onSurfaceReady = { surfaceReadyCalls += 1 },
            )
            assertEquals(2, created.size)
            assertTrue(created.all { it.released })
            assertFalse(decoder.isRunning)
            assertEquals(0, surfaceReadyCalls)

            // Subsequent updateStreamFormat retries without ever propagating an exception
            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1728, 1117)
            assertEquals(4, created.size)
            assertTrue(created.all { it.released })
            assertFalse(decoder.isRunning)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun updateStreamFormatClearsStaleCsdBeforeReconfiguringNewResolution() {
        val created = mutableListOf<FakeDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = {
                val codec = FakeDecoderCodec(failEnhanced = false, failBaseline = false)
                created += codec
                codec
            }
        }
        try {
            val staleCsd = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)
            decoder.configureAndStart(
                surface = allocateStubSurface(),
                mimeType = MediaFormat.MIMETYPE_VIDEO_HEVC,
                width = 1670,
                height = 1080,
            )
            assertEquals(1, created.size)
            assertEquals(1670 to 1080, decoder.videoSize.value)

            decoder.submitAnnexBFrame(
                nalBytes = staleCsd,
                ptsUs = 0L,
                isCodecConfig = true,
                isKeyFrame = false,
                mimeHint = MediaFormat.MIMETYPE_VIDEO_HEVC,
            )
            assertEquals(1, created[0].queuedInputs.size)
            assertEquals(MediaCodec.BUFFER_FLAG_CODEC_CONFIG, created[0].queuedInputs[0].second)

            decoder.updateStreamFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, 1920, 1080)
            assertEquals(2, created.size)
            assertTrue(created[0].released)
            assertTrue(created[1].started)
            assertTrue(
                "Stale 1670x1080 CSD must not be replayed into new 1920x1080 decoder instance",
                created[1].queuedInputs.isEmpty(),
            )
            assertEquals(1920 to 1080, decoder.videoSize.value)
        } finally {
            decoder.release(clearCsd = true)
        }
    }

    @Test
    fun resolveOutputDimensionsAppliesValidCropAndFallsBackSafely() {
        assertEquals(
            1670 to 1080,
            resolveOutputDimensions(
                width = 1680,
                height = 1088,
                cropLeft = 0,
                cropRight = 1669,
                cropTop = 0,
                cropBottom = 1079,
            ),
        )
        assertEquals(
            1920 to 1080,
            resolveOutputDimensions(
                width = 1920,
                height = 1080,
                cropLeft = null,
                cropRight = null,
                cropTop = null,
                cropBottom = null,
            ),
        )
        // Partial nulls or out-of-range / inverted crop bounds fall back to width x height
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, 0, 1669, null, 1079))
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, -1, 1669, 0, 1079))
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, 100, 50, 0, 1079))
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, 0, 1680, 0, 1079))
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, 0, 1669, 0, 1088))
        assertEquals(1680 to 1088, resolveOutputDimensions(1680, 1088, 0, 1669, 500, 100))
    }

    @Test
    fun uxPlayBridgeUpdateBroadcastNameSkipsDuplicateAdvertisedName() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val bridge = UxPlayBridge(
                coordinator = coordinator,
                videoDecoder = LowLatencySurfaceDecoder(),
                audioSink = LowLatencyAudioSink(),
                nsdManager = null,
                onHlsUrlRequested = { _, _ -> },
            )
            val updates = mutableListOf<String>()
            bridge.updateBroadcastNameHookForTest = { name ->
                updates += name
                true
            }

            bridge.updateBroadcastName("会议室 301")
            bridge.updateBroadcastName("会议室 301")
            bridge.updateBroadcastName("会议室 301")
            bridge.updateBroadcastName("海棠厅")
            bridge.updateBroadcastName("海棠厅")

            assertEquals(listOf("会议室 301", "海棠厅"), updates)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun buildMediaFileCacheKeyChangesWhenInPlaceFileContentOrTimestampChanges() {
        val tempDir = Files.createTempDirectory("qs-media-cache-key-").toFile()
        try {
            val file = File(tempDir, "logo.png")
            file.writeBytes(ByteArray(8) { it.toByte() })
            file.setLastModified(1_700_000_000_000L)
            val key1 = com.quickscreen.tv.ui.buildMediaFileCacheKey(file)

            file.writeBytes(ByteArray(24) { (it + 1).toByte() })
            file.setLastModified(1_700_000_005_000L)
            val key2 = com.quickscreen.tv.ui.buildMediaFileCacheKey(file)

            assertNotEquals(key1, key2)
        } finally {
            tempDir.deleteRecursively()
        }
    }

    private class FakeDecoderCodec(
        private val failEnhanced: Boolean,
        private val failBaseline: Boolean,
        private val spec: VideoCodecSpec = VideoCodecSpec(),
    ) : DecoderCodec {
        val configureEnhancedFlags = mutableListOf<Boolean>()
        val queuedInputs = mutableListOf<Pair<ByteArray, Int>>()
        private val inputBuffer = ByteBuffer.allocate(1024)
        @Volatile var started: Boolean = false
        @Volatile var released: Boolean = false

        override fun querySpec(mimeType: String): VideoCodecSpec = spec

        override fun configure(format: MediaFormat, surface: Surface, enhanced: Boolean) {
            configureEnhancedFlags += enhanced
            if (enhanced && failEnhanced) {
                throw IllegalArgumentException("Simulated enhanced MediaCodec configure rejection")
            }
            if (!enhanced && failBaseline) {
                throw IllegalStateException("Simulated baseline MediaCodec configure rejection")
            }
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

        override fun dequeueInputBuffer(timeoutUs: Long): Int = 0
        override fun getInputBuffer(index: Int): ByteBuffer = inputBuffer
        override fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int) {
            val copy = ByteArray(size)
            inputBuffer.position(offset)
            inputBuffer.get(copy, 0, size)
            queuedInputs += copy to flags
        }

        override fun dequeueOutputBuffer(info: MediaCodec.BufferInfo, timeoutUs: Long): Int {
            Thread.sleep(25L)
            return MediaCodec.INFO_TRY_AGAIN_LATER
        }

        override fun releaseOutputBuffer(index: Int, render: Boolean) = Unit
        override val outputFormat: MediaFormat = MediaFormat()
    }

    private fun allocateStubSurface(): Surface = Surface(SurfaceTexture(0))
}
