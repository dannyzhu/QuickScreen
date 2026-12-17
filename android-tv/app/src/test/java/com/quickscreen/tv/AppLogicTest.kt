package com.quickscreen.tv

import android.graphics.SurfaceTexture
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import com.quickscreen.tv.airplay.HlsRemoteCommand
import com.quickscreen.tv.airplay.PlayerErrorOutcome
import com.quickscreen.tv.airplay.QuickScreenCoreBridge
import com.quickscreen.tv.airplay.UxPlayBridge
import com.quickscreen.tv.airplay.resolvePlayerErrorOutcome
import com.quickscreen.tv.airplay.shouldAcceptVideoRemoteCommand
import com.quickscreen.tv.config.ConfigBounds
import com.quickscreen.tv.config.DisplayConfig
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.RoomConfig
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.SessionAdmission
import com.quickscreen.tv.media.DecoderCodec
import com.quickscreen.tv.media.LipSyncDecision
import com.quickscreen.tv.media.LowLatencyAudioSink
import com.quickscreen.tv.media.LowLatencySurfaceDecoder
import com.quickscreen.tv.media.VideoCodecSpec
import com.quickscreen.tv.media.alignVideoDimensions
import com.quickscreen.tv.media.evaluateLipSyncDecision
import com.quickscreen.tv.media.resolveOutputDimensions
import com.quickscreen.tv.service.HardwareVideoCodecCap
import com.quickscreen.tv.service.formatCodecCapabilities
import com.quickscreen.tv.service.intersectDisplayAndDecoderCapabilities
import com.quickscreen.tv.service.resolvePerCodecCapabilities
import com.quickscreen.tv.service.resolveSingleCodecCapability
import com.quickscreen.tv.service.resolveSupportedCodecOrder
import com.quickscreen.tv.ui.ConnectTargetLines
import com.quickscreen.tv.ui.PixelShiftOffset
import com.quickscreen.tv.ui.QuickScreenUiState
import com.quickscreen.tv.ui.TvNetworkConnectionInfo
import com.quickscreen.tv.ui.TvNetworkTransport
import com.quickscreen.tv.ui.WallpaperMotionAxis
import com.quickscreen.tv.ui.classifyWallpaperMotionAxis
import com.quickscreen.tv.ui.computeContainRenderedImageBounds
import com.quickscreen.tv.ui.computeLissajousShift
import com.quickscreen.tv.ui.computeWallpaperMotionFrame
import com.quickscreen.tv.ui.decodeOrientedImageBounds
import com.quickscreen.tv.ui.formatCertFingerprintBlocks
import com.quickscreen.tv.ui.isJpegHeader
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
    fun uiStateFormatsDisplayAndNetworkSummaryAcrossTransportsAndFallbacks() {
        val wifi4k = QuickScreenUiState(
            lanIp = "192.168.8.56",
            displayWidth = 3840,
            displayHeight = 2160,
            displayRefreshHz = 60,
            networkInfo = TvNetworkConnectionInfo(
                transport = TvNetworkTransport.WIFI,
                ssid = "HomeSweetHome",
                bandLabel = "5G",
                linkSpeedMbps = 866,
            ),
        )
        assertEquals(
            "4K 3840×2160@60Hz · Wi-Fi: HomeSweetHome (5G)",
            wifi4k.displayAndNetworkSummary,
        )

        val wifiFallbackConfigSsid = QuickScreenUiState(
            config = QuickScreenConfig(
                display = DisplayConfig(wifiSsid = "Office-5G"),
            ),
            lanIp = "192.168.8.56",
            displayWidth = 1920,
            displayHeight = 1080,
            displayRefreshHz = 60,
            networkInfo = TvNetworkConnectionInfo(
                transport = TvNetworkTransport.WIFI,
                ssid = "<unknown ssid>",
                bandLabel = "5G",
            ),
        )
        assertEquals(
            "1080p 1920×1080@60Hz · Wi-Fi: Office-5G (5G)",
            wifiFallbackConfigSsid.displayAndNetworkSummary,
        )

        val wifiUnknownNoConfig = QuickScreenUiState(
            config = QuickScreenConfig(
                display = DisplayConfig(wifiSsid = ""),
            ),
            lanIp = "192.168.8.56",
            displayWidth = 1920,
            displayHeight = 1080,
            displayRefreshHz = 60,
            networkInfo = TvNetworkConnectionInfo(
                transport = TvNetworkTransport.WIFI,
                ssid = "<unknown ssid>",
                bandLabel = "2.4G",
            ),
        )
        assertEquals(
            "1080p 1920×1080@60Hz · Wi-Fi 已连接 (2.4G)",
            wifiUnknownNoConfig.displayAndNetworkSummary,
        )

        val ethernet4k = QuickScreenUiState(
            lanIp = "192.168.8.56",
            displayWidth = 3840,
            displayHeight = 2160,
            displayRefreshHz = 60,
            networkInfo = TvNetworkConnectionInfo(
                transport = TvNetworkTransport.ETHERNET,
            ),
        )
        assertEquals(
            "4K 3840×2160@60Hz · 有线网络已连接",
            ethernet4k.displayAndNetworkSummary,
        )

        val disconnected720p = QuickScreenUiState(
            lanIp = "",
            displayWidth = 1280,
            displayHeight = 720,
            displayRefreshHz = 60,
            networkInfo = TvNetworkConnectionInfo(
                transport = TvNetworkTransport.DISCONNECTED,
            ),
        )
        assertEquals(
            "720p 1280×720@60Hz · 网络未连接",
            disconnected720p.displayAndNetworkSummary,
        )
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
    fun uxPlayBridgeMirrorStartSkipsEagerAudioTrackAndReconfiguresOnRotation() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val created = mutableListOf<FakeDecoderCodec>()
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = {
                FakeDecoderCodec(failEnhanced = false, failBaseline = false).also { created += it }
            }
        }
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val audioSink = LowLatencyAudioSink()
            val bridge = UxPlayBridge(
                coordinator = coordinator,
                videoDecoder = decoder,
                audioSink = audioSink,
                nsdManager = null,
                onHlsUrlRequested = { _, _ -> },
            )

            decoder.attachSurfaceForTest(allocateStubSurface())
            assertTrue(bridge.onNativeMirrorStartWithFormat("iPhone", isHevc = false, width = 742, height = 1080))
            bridge.onNativeVideoFormat(isHevc = false, width = 742, height = 1080)

            assertEquals(0, audioSink.startInvocationCountForTest)
            assertFalse(audioSink.isStarted)
            assertEquals(1, created.size)
            assertEquals(742 to 1080, decoder.videoSize.value)

            bridge.onNativeVideoFormat(isHevc = false, width = 1920, height = 886)
            assertEquals(2, created.size)
            assertEquals(1920 to 886, decoder.videoSize.value)
        } finally {
            decoder.release(clearCsd = true)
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

    @Test
    fun classifyWallpaperMotionAxisSelectsAxisFromImageAndViewportAspectRatios() {
        // Disabled -> STATIC regardless of aspect ratio
        assertEquals(
            WallpaperMotionAxis.STATIC,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = false,
                viewportWidthPx = 1920f,
                viewportHeightPx = 1080f,
                imageWidthPx = 1080,
                imageHeightPx = 1920,
            ),
        )

        // Tall portrait image on 16:9 viewport -> PAN_VERTICAL
        assertEquals(
            WallpaperMotionAxis.PAN_VERTICAL,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = true,
                viewportWidthPx = 1920f,
                viewportHeightPx = 1080f,
                imageWidthPx = 1080,
                imageHeightPx = 2400,
            ),
        )

        // Wide panorama on 16:9 viewport -> PAN_HORIZONTAL
        assertEquals(
            WallpaperMotionAxis.PAN_HORIZONTAL,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = true,
                viewportWidthPx = 1920f,
                viewportHeightPx = 1080f,
                imageWidthPx = 3840,
                imageHeightPx = 1080,
            ),
        )

        // 16:9 landscape image inside narrower split card (~1152x1080) -> PAN_HORIZONTAL
        assertEquals(
            WallpaperMotionAxis.PAN_HORIZONTAL,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = true,
                viewportWidthPx = 1152f,
                viewportHeightPx = 1080f,
                imageWidthPx = 1920,
                imageHeightPx = 1080,
            ),
        )

        // Matched 16:9 on 16:9 -> ZOOM_BREATHE
        assertEquals(
            WallpaperMotionAxis.ZOOM_BREATHE,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = true,
                viewportWidthPx = 1920f,
                viewportHeightPx = 1080f,
                imageWidthPx = 1920,
                imageHeightPx = 1080,
            ),
        )

        // Built-in gradient / unknown bounds -> ZOOM_BREATHE
        assertEquals(
            WallpaperMotionAxis.ZOOM_BREATHE,
            classifyWallpaperMotionAxis(
                dynamicMotionEnabled = true,
                viewportWidthPx = 1920f,
                viewportHeightPx = 1080f,
                imageWidthPx = 0,
                imageHeightPx = 0,
            ),
        )
    }

    @Test
    fun computeWallpaperMotionFramePreventsBlackBarBleedAndSupportsContainAndInvertDirection() {
        // STATIC frame has identity transform
        val staticFrame = computeWallpaperMotionFrame(
            dynamicMotionEnabled = false,
            fitMode = "cover",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 1080,
            imageHeightPx = 1920,
            phase = 0.7f,
        )
        assertEquals(WallpaperMotionAxis.STATIC, staticFrame.axis)
        assertEquals(1f, staticFrame.scale, 1e-4f)
        assertEquals(0f, staticFrame.translationXPx, 1e-4f)
        assertEquals(0f, staticFrame.translationYPx, 1e-4f)

        // Cover-mode edge-bleed verification across all phases 0f..1f for diverse aspect ratios
        val coverCases = listOf(
            Triple(1920f to 1080f, 1080 to 2400, WallpaperMotionAxis.PAN_VERTICAL),
            Triple(1920f to 1080f, 1000 to 5000, WallpaperMotionAxis.PAN_VERTICAL),
            Triple(1920f to 1080f, 3840 to 1080, WallpaperMotionAxis.PAN_HORIZONTAL),
            Triple(1920f to 1080f, 6000 to 1000, WallpaperMotionAxis.PAN_HORIZONTAL),
            Triple(1152f to 1080f, 1920 to 1080, WallpaperMotionAxis.PAN_HORIZONTAL),
            Triple(1920f to 1080f, 1920 to 1080, WallpaperMotionAxis.ZOOM_BREATHE),
        )
        for ((viewport, image, expectedAxis) in coverCases) {
            val (vw, vh) = viewport
            val (iw, ih) = image
            var maxAbsTx = 0f
            var maxAbsTy = 0f
            var maxScale = 0f
            for (step in 0..20) {
                val phase = step / 20f
                val f = computeWallpaperMotionFrame(
                    dynamicMotionEnabled = true,
                    fitMode = "cover",
                    viewportWidthPx = vw,
                    viewportHeightPx = vh,
                    imageWidthPx = iw,
                    imageHeightPx = ih,
                    phase = phase,
                )
                assertEquals(expectedAxis, f.axis)
                val halfScaledW = (f.surfaceWidthPx * f.scale) / 2f
                val halfScaledH = (f.surfaceHeightPx * f.scale) / 2f
                // Left edge <= 0, right edge >= vw, top edge <= 0, bottom edge >= vh (zero black-bar bleed)
                assertTrue(
                    "Horizontal edge bleed for $image on $viewport at phase=$phase",
                    halfScaledW - kotlin.math.abs(f.translationXPx) >= vw / 2f - 0.01f,
                )
                assertTrue(
                    "Vertical edge bleed for $image on $viewport at phase=$phase",
                    halfScaledH - kotlin.math.abs(f.translationYPx) >= vh / 2f - 0.01f,
                )
                maxAbsTx = maxOf(maxAbsTx, kotlin.math.abs(f.translationXPx))
                maxAbsTy = maxOf(maxAbsTy, kotlin.math.abs(f.translationYPx))
                maxScale = maxOf(maxScale, f.scale)
            }
            when (expectedAxis) {
                WallpaperMotionAxis.PAN_VERTICAL -> {
                    assertTrue(maxAbsTy > 10f)
                    assertEquals(0f, maxAbsTx, 1e-4f)
                }
                WallpaperMotionAxis.PAN_HORIZONTAL -> {
                    assertTrue(maxAbsTx > 10f)
                    assertEquals(0f, maxAbsTy, 1e-4f)
                }
                WallpaperMotionAxis.ZOOM_BREATHE -> {
                    assertEquals(1.12f, maxScale, 1e-3f)
                    assertEquals(0f, maxAbsTx, 1e-4f)
                    assertEquals(0f, maxAbsTy, 1e-4f)
                }
                else -> Unit
            }
        }

        // Contain mode never exceeds scale 1.0f and keeps all four corners inside viewport
        val containVert0 = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "contain",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 1080,
            imageHeightPx = 1920,
            phase = 0f,
        )
        assertEquals(WallpaperMotionAxis.PAN_VERTICAL, containVert0.axis)
        assertEquals(1920f, containVert0.surfaceWidthPx, 1e-3f)
        assertEquals(1080f, containVert0.surfaceHeightPx, 1e-3f)
        assertEquals(0.94f, containVert0.scale, 1e-4f)
        val containVertBounds = computeContainRenderedImageBounds(1920f, 1080f, 1080, 1920, containVert0)
        assertTrue(containVertBounds.left >= -0.01f && containVertBounds.right <= 1920.01f)
        assertTrue(containVertBounds.top >= -0.01f && containVertBounds.bottom <= 1080.01f)

        val containHoriz1 = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "contain",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 3840,
            imageHeightPx = 1080,
            phase = 1f,
        )
        assertEquals(WallpaperMotionAxis.PAN_HORIZONTAL, containHoriz1.axis)
        assertEquals(0.94f, containHoriz1.scale, 1e-4f)
        val containHorizBounds = computeContainRenderedImageBounds(1920f, 1080f, 3840, 1080, containHoriz1)
        assertTrue(containHorizBounds.left >= -0.01f && containHorizBounds.right <= 1920.01f)
        assertTrue(containHorizBounds.top >= -0.01f && containHorizBounds.bottom <= 1080.01f)

        // invertDirection mirrors pan sign and zoom progress cleanly
        val normalPan = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "cover",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 3840,
            imageHeightPx = 1080,
            phase = 0.25f,
            invertDirection = false,
        )
        val invertedPan = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "cover",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 3840,
            imageHeightPx = 1080,
            phase = 0.25f,
            invertDirection = true,
        )
        assertEquals(-normalPan.translationXPx, invertedPan.translationXPx, 0.01f)

        val normalZoom = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "cover",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 1920,
            imageHeightPx = 1080,
            phase = 0f,
            invertDirection = false,
        )
        val invertedZoom = computeWallpaperMotionFrame(
            dynamicMotionEnabled = true,
            fitMode = "cover",
            viewportWidthPx = 1920f,
            viewportHeightPx = 1080f,
            imageWidthPx = 1920,
            imageHeightPx = 1080,
            phase = 0f,
            invertDirection = true,
        )
        assertEquals(1.00f, normalZoom.scale, 1e-4f)
        assertEquals(1.12f, invertedZoom.scale, 1e-4f)
    }

    @Test
    fun decodeOrientedImageBoundsSkipsExifForWebpAndPngAndReadsExifForJpeg() {
        val tempDir = Files.createTempDirectory("qs-image-bounds-").toFile()
        try {
            val webpFile = File(tempDir, "poster.webp").apply {
                writeBytes(byteArrayOf('R'.code.toByte(), 'I'.code.toByte(), 'F'.code.toByte(), 'F'.code.toByte(), 0, 0, 0, 0, 'W'.code.toByte(), 'E'.code.toByte(), 'B'.code.toByte(), 'P'.code.toByte()))
            }
            val pngFile = File(tempDir, "poster.png").apply {
                writeBytes(byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 0x0D, 0x0A, 0x1A, 0x0A))
            }
            val jpegFile = File(tempDir, "photo.jpg").apply {
                writeBytes(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE1.toByte(), 0x00, 0x10))
            }

            assertFalse(isJpegHeader(webpFile))
            assertFalse(isJpegHeader(pngFile))
            assertTrue(isJpegHeader(jpegFile))

            val failIfExifCalled: (File) -> Int = {
                throw AssertionError("ExifInterface must not be called for non-JPEG file ${it.name}")
            }
            assertEquals(
                1920 to 1080,
                decodeOrientedImageBounds(
                    file = webpFile,
                    boundsReader = { 1920 to 1080 },
                    exifOrientationReader = failIfExifCalled,
                ),
            )
            assertEquals(
                1280 to 720,
                decodeOrientedImageBounds(
                    file = pngFile,
                    boundsReader = { 1280 to 720 },
                    exifOrientationReader = failIfExifCalled,
                ),
            )

            var jpegExifCalled = false
            assertEquals(
                1080 to 1920,
                decodeOrientedImageBounds(
                    file = jpegFile,
                    boundsReader = { 1920 to 1080 },
                    exifOrientationReader = {
                        jpegExifCalled = true
                        ExifInterface.ORIENTATION_ROTATE_90
                    },
                ),
            )
            assertTrue(jpegExifCalled)
        } finally {
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun shouldAcceptVideoRemoteCommandEnforcesProtocolAndSessionIdIsolation() {
        val airplayScrub = HlsRemoteCommand.Scrub(positionMs = 45_000L, sessionId = "ap-vid-1", sourceMode = "airplay_video")
        val dlnaScrubSameId = HlsRemoteCommand.Scrub(positionMs = 45_000L, sessionId = "ap-vid-1", sourceMode = "dlna_video")
        val dlnaScrubOwnId = HlsRemoteCommand.Scrub(positionMs = 45_000L, sessionId = "dlna-vid-2", sourceMode = "dlna_video")
        val staleAirplayStop = HlsRemoteCommand.Stop(sessionId = "ap-vid-old", sourceMode = "airplay_video")

        assertTrue(shouldAcceptVideoRemoteCommand(airplayScrub, activeSessionId = "ap-vid-1", activeMode = "airplay_video"))
        assertFalse(shouldAcceptVideoRemoteCommand(dlnaScrubSameId, activeSessionId = "ap-vid-1", activeMode = "airplay_video"))
        assertFalse(shouldAcceptVideoRemoteCommand(dlnaScrubOwnId, activeSessionId = "ap-vid-1", activeMode = "airplay_video"))
        assertTrue(shouldAcceptVideoRemoteCommand(dlnaScrubOwnId, activeSessionId = "dlna-vid-2", activeMode = "dlna_video"))
        assertFalse(shouldAcceptVideoRemoteCommand(staleAirplayStop, activeSessionId = "ap-vid-1", activeMode = "airplay_video"))
        assertFalse(shouldAcceptVideoRemoteCommand(airplayScrub, activeSessionId = "", activeMode = "airplay_video"))
        assertFalse(shouldAcceptVideoRemoteCommand(airplayScrub, activeSessionId = null, activeMode = "airplay_video"))
    }

    @Test
    fun intersectDisplayAndDecoderCapabilitiesClamps4KDisplayToHardwareDecoderLimits() {
        // 4K60 HDMI + 1080p60 hardware decoder cap -> 1920x1080@60
        assertEquals(
            Triple(1920, 1080, 60),
            intersectDisplayAndDecoderCapabilities(
                displayWidth = 3840,
                displayHeight = 2160,
                displayRefreshHz = 60,
                decoderCaps = listOf(
                    HardwareVideoCodecCap("h264", maxWidth = 1920, maxHeight = 1080, maxFpsAt4K = 0, maxFpsAt1080p = 60),
                ),
            ),
        )

        // 4K60 HDMI + 4K30 hardware decoder cap -> 3840x2160@30
        assertEquals(
            Triple(3840, 2160, 30),
            intersectDisplayAndDecoderCapabilities(
                displayWidth = 3840,
                displayHeight = 2160,
                displayRefreshHz = 60,
                decoderCaps = listOf(
                    HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 30, maxFpsAt1080p = 60),
                ),
            ),
        )

        // Mixed codecs: picks highest effective pixel area, tie-breaking by effective FPS
        assertEquals(
            Triple(3840, 2160, 60),
            intersectDisplayAndDecoderCapabilities(
                displayWidth = 3840,
                displayHeight = 2160,
                displayRefreshHz = 60,
                decoderCaps = listOf(
                    HardwareVideoCodecCap("h264", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 30, maxFpsAt1080p = 60),
                    HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
                ),
            ),
        )

        // 1080p60 HDMI + 4K60 decoder -> bounded by HDMI output 1920x1080@60
        assertEquals(
            Triple(1920, 1080, 60),
            intersectDisplayAndDecoderCapabilities(
                displayWidth = 3840,
                displayHeight = 2160,
                displayRefreshHz = 60,
                decoderCaps = listOf(
                    HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 0, maxFpsAt1080p = 60),
                ),
            ),
        )
        assertEquals(
            Triple(1920, 1080, 60),
            intersectDisplayAndDecoderCapabilities(
                displayWidth = 1920,
                displayHeight = 1080,
                displayRefreshHz = 60,
                decoderCaps = listOf(
                    HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
                ),
            ),
        )

        // A4: unsupported 4K (maxFpsAt4K=0) must clamp to 1080p60, never 4K24
        assertEquals(
            Triple(1920, 1080, 60),
            resolveSingleCodecCapability(
                dispW = 3840,
                dispH = 2160,
                dispHz = 60,
                cap = HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 0, maxFpsAt1080p = 60),
            ),
        )

        // A4: mixed HEVC 1080p60 + AVC 4K60 -> unified max_res follows preferred HEVC (1080p60), codec_caps exposes both
        val mixedCaps = listOf(
            HardwareVideoCodecCap("h265", maxWidth = 1920, maxHeight = 1080, maxFpsAt4K = 0, maxFpsAt1080p = 60),
            HardwareVideoCodecCap("h264", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
        )
        assertEquals(
            Triple(1920, 1080, 60),
            intersectDisplayAndDecoderCapabilities(3840, 2160, 60, mixedCaps),
        )
        val mixedPerCodec = resolvePerCodecCapabilities(3840, 2160, 60, mixedCaps)
        assertEquals(
            "h265:1920x1080@60,h264:3840x2160@60",
            formatCodecCapabilities(mixedPerCodec),
        )

        // A4: Fire TV Stick 4K (HEVC 4K60 + AVC 1080p60) -> unified max_res 4K60 + per-codec codec_caps
        val fireTvCaps = listOf(
            HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
            HardwareVideoCodecCap("h264", maxWidth = 1920, maxHeight = 1080, maxFpsAt4K = 0, maxFpsAt1080p = 60),
        )
        assertEquals(
            Triple(3840, 2160, 60),
            intersectDisplayAndDecoderCapabilities(3840, 2160, 60, fireTvCaps),
        )
        assertEquals(
            "h265:3840x2160@60,h264:1920x1080@60",
            formatCodecCapabilities(resolvePerCodecCapabilities(3840, 2160, 60, fireTvCaps)),
        )
    }

    @Test
    fun resolveSupportedCodecOrderAndCoreBridgeSyncHardwareCodecs() {
        // S1/R4: AVC-only TV must advertise only ["h264"], never ["h265", "h264"]
        val avcOnlyPerCodec = resolvePerCodecCapabilities(
            displayWidth = 3840,
            displayHeight = 2160,
            displayRefreshHz = 60,
            decoderCaps = listOf(
                HardwareVideoCodecCap("h264", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
            ),
        )
        assertEquals(listOf("h264"), resolveSupportedCodecOrder(avcOnlyPerCodec))

        // HEVC-only TV advertises only ["h265"]
        val hevcOnlyPerCodec = resolvePerCodecCapabilities(
            displayWidth = 3840,
            displayHeight = 2160,
            displayRefreshHz = 60,
            decoderCaps = listOf(
                HardwareVideoCodecCap("h265", maxWidth = 3840, maxHeight = 2160, maxFpsAt4K = 60, maxFpsAt1080p = 60),
            ),
        )
        assertEquals(listOf("h265"), resolveSupportedCodecOrder(hevcOnlyPerCodec))

        // Dual hardware decoders prefer h265 before h264 regardless of map insertion order
        assertEquals(
            listOf("h265", "h264"),
            resolveSupportedCodecOrder(
                linkedMapOf(
                    "h264" to Triple(3840, 2160, 60),
                    "h265" to Triple(1920, 1080, 60),
                ),
            ),
        )

        // Empty hardware probe falls back safely to universal baseline ["h264"]
        assertEquals(listOf("h264"), resolveSupportedCodecOrder(emptyMap()))

        // QuickScreenCoreBridge caches normalized codecs and forwards CSV to JNI hook
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val bridge = QuickScreenCoreBridge(coordinator, LowLatencySurfaceDecoder(), LowLatencyAudioSink())
            val pushedCsvs = mutableListOf<String>()
            bridge.setSupportedCodecsHookForTest = { csv ->
                pushedCsvs += csv
                0
            }

            assertTrue(bridge.setSupportedCodecs(listOf(" H264 ", "h264")))
            assertEquals(listOf("h264"), bridge.cachedSupportedCodecsForTest())
            assertEquals(listOf("h264"), pushedCsvs)

            assertFalse(bridge.setSupportedCodecs(emptyList()))
            assertEquals(listOf("h264"), bridge.cachedSupportedCodecsForTest())

            assertTrue(bridge.setSupportedCodecs(listOf("h265", "h264")))
            assertEquals(listOf("h265", "h264"), bridge.cachedSupportedCodecsForTest())
            assertEquals(listOf("h264", "h265,h264"), pushedCsvs)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun resolvePlayerErrorOutcomeRetriesStrictAvcOnceThenAutoExitsWithErrorToast() {
        val first = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = false,
            errorCodeName = "ERROR_CODE_DECODER_INIT_FAILED",
        )
        assertTrue(first is PlayerErrorOutcome.RetryStrictAvc)
        assertTrue((first as PlayerErrorOutcome.RetryStrictAvc).osdHint.contains("H.264"))

        val second = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = true,
            errorCodeName = "ERROR_CODE_IO_BAD_HTTP_STATUS",
        )
        assertTrue(second is PlayerErrorOutcome.AutoExit)
        val exit = second as PlayerErrorOutcome.AutoExit
        assertEquals("player_error:ERROR_CODE_IO_BAD_HTTP_STATUS", exit.reason)
        assertTrue(exit.errorToast.contains("ERROR_CODE_IO_BAD_HTTP_STATUS"))
        assertTrue(exit.errorToast.contains("已自动返回待机"))
    }

    @Test
    fun evaluateLipSyncDecisionTriggersCorrectionsUnderUnifiedClockJitterAndSkipsIndependentClocks() {
        val baseVideoMs = 1_700_000_000_000L
        // In-sync within ±40ms tolerance -> PLAY_DIRECT
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs, baseVideoMs))
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs - 40L, baseVideoMs))
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs + 40L, baseVideoMs))

        // Lagging audio (-41ms .. -1999ms) -> DROP_LAGGING_AUDIO
        assertEquals(LipSyncDecision.DROP_LAGGING_AUDIO, evaluateLipSyncDecision(baseVideoMs - 65L, baseVideoMs))
        assertEquals(LipSyncDecision.DROP_LAGGING_AUDIO, evaluateLipSyncDecision(baseVideoMs - 1_500L, baseVideoMs))

        // Early audio (+41ms .. +499ms) -> PREPEND_SILENCE_FOR_EARLY_AUDIO
        assertEquals(LipSyncDecision.PREPEND_SILENCE_FOR_EARLY_AUDIO, evaluateLipSyncDecision(baseVideoMs + 80L, baseVideoMs))
        assertEquals(LipSyncDecision.PREPEND_SILENCE_FOR_EARLY_AUDIO, evaluateLipSyncDecision(baseVideoMs + 450L, baseVideoMs))

        // Independent clocks (> 2s apart) or zero PTS -> PLAY_DIRECT (never permanent mute)
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs - 5_000L, baseVideoMs))
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs + 5_000L, baseVideoMs))
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(baseVideoMs, 0L))
        assertEquals(LipSyncDecision.PLAY_DIRECT, evaluateLipSyncDecision(0L, baseVideoMs))
    }

    @Test
    fun containWallpaperMotionKeepsAllFourCornersInsideViewportAcrossFullCycle() {
        val vw = 1920f
        val vh = 1080f
        val cases = listOf(
            Triple(1920, 1080, WallpaperMotionAxis.ZOOM_BREATHE),
            Triple(1080, 1920, WallpaperMotionAxis.PAN_VERTICAL),
            Triple(3840, 1080, WallpaperMotionAxis.PAN_HORIZONTAL),
        )
        for ((iw, ih, expectedAxis) in cases) {
            for (invert in listOf(false, true)) {
                var minScale = Float.MAX_VALUE
                var maxScale = 0f
                var minTx = Float.MAX_VALUE
                var maxTx = -Float.MAX_VALUE
                var minTy = Float.MAX_VALUE
                var maxTy = -Float.MAX_VALUE
                for (step in 0..40) {
                    val phase = step / 40f
                    val frame = computeWallpaperMotionFrame(
                        dynamicMotionEnabled = true,
                        fitMode = "contain",
                        viewportWidthPx = vw,
                        viewportHeightPx = vh,
                        imageWidthPx = iw,
                        imageHeightPx = ih,
                        phase = phase,
                        invertDirection = invert,
                    )
                    assertEquals(expectedAxis, frame.axis)
                    assertTrue(
                        "Contain scale must never exceed 1.0f for ${iw}x$ih at phase=$phase (got ${frame.scale})",
                        frame.scale <= 1.0f + 1e-5f,
                    )
                    val bounds = computeContainRenderedImageBounds(vw, vh, iw, ih, frame)
                    assertTrue("Left corner clipped for ${iw}x$ih at phase=$phase: ${bounds.left}", bounds.left >= -0.01f)
                    assertTrue("Top corner clipped for ${iw}x$ih at phase=$phase: ${bounds.top}", bounds.top >= -0.01f)
                    assertTrue("Right corner clipped for ${iw}x$ih at phase=$phase: ${bounds.right}", bounds.right <= vw + 0.01f)
                    assertTrue("Bottom corner clipped for ${iw}x$ih at phase=$phase: ${bounds.bottom}", bounds.bottom <= vh + 0.01f)

                    minScale = minOf(minScale, frame.scale)
                    maxScale = maxOf(maxScale, frame.scale)
                    minTx = minOf(minTx, frame.translationXPx)
                    maxTx = maxOf(maxTx, frame.translationXPx)
                    minTy = minOf(minTy, frame.translationYPx)
                    maxTy = maxOf(maxTy, frame.translationYPx)
                }
                when (expectedAxis) {
                    WallpaperMotionAxis.ZOOM_BREATHE -> {
                        assertEquals(0.94f, minScale, 1e-3f)
                        assertEquals(1.00f, maxScale, 1e-3f)
                    }
                    WallpaperMotionAxis.PAN_VERTICAL -> {
                        assertTrue("Expected subtle vertical pan in Contain", maxTy - minTy > 10f)
                        assertEquals(0f, maxTx, 1e-4f)
                    }
                    WallpaperMotionAxis.PAN_HORIZONTAL -> {
                        assertTrue("Expected subtle horizontal pan in Contain", maxTx - minTx > 10f)
                        assertEquals(0f, maxTy, 1e-4f)
                    }
                    else -> Unit
                }
            }
        }
    }

    @Test
    fun shouldPromptOverlayPermissionForAutoStartCoversApiLevelsRefusalAndReturn() {
        // Android 7.1 (API 25) does not require overlay permission for boot auto-start
        assertFalse(
            shouldPromptOverlayPermissionForAutoStart(
                sdkInt = Build.VERSION_CODES.N_MR1,
                previousAutoStart = false,
                nextAutoStart = true,
                canDrawOverlays = false,
                alreadyPromptedInCurrentEnableCycle = false,
            ),
        )

        // Android 10 (API 29) & Android 15 (API 35) prompt on first false -> true when permission missing
        for (sdk in listOf(Build.VERSION_CODES.Q, 35)) {
            assertTrue(
                shouldPromptOverlayPermissionForAutoStart(
                    sdkInt = sdk,
                    previousAutoStart = false,
                    nextAutoStart = true,
                    canDrawOverlays = false,
                    alreadyPromptedInCurrentEnableCycle = false,
                ),
            )
            // After user declines ("稍后再说"), do not re-prompt in same enable cycle
            assertFalse(
                shouldPromptOverlayPermissionForAutoStart(
                    sdkInt = sdk,
                    previousAutoStart = false,
                    nextAutoStart = true,
                    canDrawOverlays = false,
                    alreadyPromptedInCurrentEnableCycle = true,
                ),
            )
            // Already enabled (true -> true) does not re-prompt on unrelated config edits
            assertFalse(
                shouldPromptOverlayPermissionForAutoStart(
                    sdkInt = sdk,
                    previousAutoStart = true,
                    nextAutoStart = true,
                    canDrawOverlays = false,
                    alreadyPromptedInCurrentEnableCycle = false,
                ),
            )
            // Turning OFF never prompts
            assertFalse(
                shouldPromptOverlayPermissionForAutoStart(
                    sdkInt = sdk,
                    previousAutoStart = true,
                    nextAutoStart = false,
                    canDrawOverlays = false,
                    alreadyPromptedInCurrentEnableCycle = false,
                ),
            )
            // Returning from settings with overlay permission granted never prompts
            assertFalse(
                shouldPromptOverlayPermissionForAutoStart(
                    sdkInt = sdk,
                    previousAutoStart = false,
                    nextAutoStart = true,
                    canDrawOverlays = true,
                    alreadyPromptedInCurrentEnableCycle = false,
                ),
            )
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
