package com.quickscreen.tv

import android.graphics.SurfaceTexture
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import androidx.annotation.OptIn
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.ts.DefaultTsPayloadReaderFactory
import com.quickscreen.tv.airplay.HlsRemoteCommand
import com.quickscreen.tv.airplay.PendingHlsTransportState
import com.quickscreen.tv.airplay.PlayerErrorOutcome
import com.quickscreen.tv.airplay.QuickScreenCoreBridge
import com.quickscreen.tv.airplay.UxPlayBridge
import com.quickscreen.tv.airplay.VideoPlaybackStateReport
import com.quickscreen.tv.airplay.buildVideoPlaybackStateReport
import com.quickscreen.tv.airplay.canReuseVideoDecoderOnFormatChange
import com.quickscreen.tv.airplay.computeEffectiveAirPlayRate
import com.quickscreen.tv.airplay.defaultTsPayloadReaderFlags
import com.quickscreen.tv.airplay.hasPostFirstFrameVideoFreeze
import com.quickscreen.tv.airplay.inferInitialStreamMimeType
import com.quickscreen.tv.airplay.resolvePlayerErrorOutcome
import com.quickscreen.tv.airplay.sanitizeMediaUrlForLog
import com.quickscreen.tv.airplay.selectSoftwareSafeVideoTrackIndices
import com.quickscreen.tv.airplay.shouldAcceptVideoRemoteCommand
import com.quickscreen.tv.airplay.shouldDisableSeamlessCodecAdaptation
import com.quickscreen.tv.airplay.shouldUseSetOutputSurfaceWorkaround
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
import com.quickscreen.tv.ui.WallpaperCrossfadeState
import com.quickscreen.tv.ui.WallpaperMotionAxis
import com.quickscreen.tv.ui.classifyWallpaperMotionAxis
import com.quickscreen.tv.ui.computeContainRenderedImageBounds
import com.quickscreen.tv.ui.computeLissajousShift
import com.quickscreen.tv.ui.computeWallpaperCrossfadeAlphas
import com.quickscreen.tv.ui.computeWallpaperMotionFrame
import com.quickscreen.tv.ui.decodeOrientedImageBounds
import com.quickscreen.tv.ui.formatCertFingerprintBlocks
import com.quickscreen.tv.ui.isJpegHeader
import com.quickscreen.tv.ui.reduceWallpaperFadeFinished
import com.quickscreen.tv.ui.reduceWallpaperDecodeFinished
import com.quickscreen.tv.ui.reduceWallpaperTargetChanged
import com.quickscreen.tv.ui.resolveStandbyShiftOffsets
import com.quickscreen.tv.ui.resolveWallpaperSlideSpec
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
    fun fullScreenSessionsStayAwakeRegardlessOfWelcomePageSetting() {
        for (state in CastState.entries) {
            assertTrue(shouldKeepScreenOn(state, true))
            assertEquals(state != CastState.IDLE, shouldKeepScreenOn(state, false))
        }
    }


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
        assertEquals(30, ConfigBounds.QR_SIZE_DP_DEFAULT)
        assertEquals(30, defaults.qrSizeDp)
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
    fun uxPlayBridgeMirrorToYouTubeHlsHandoffReleasesDecoderAndIgnoresLateMirrorEnd() {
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
            val hlsRequests = mutableListOf<Pair<String, Double>>()
            var decoderRunningDuringHlsCallback = true
            val bridge = UxPlayBridge(
                coordinator = coordinator,
                videoDecoder = decoder,
                audioSink = audioSink,
                nsdManager = null,
                onHlsUrlRequested = { url, startPos ->
                    decoderRunningDuringHlsCallback = decoder.isRunning
                    hlsRequests += url to startPos
                },
            )

            decoder.attachSurfaceForTest(allocateStubSurface())
            assertTrue(bridge.onNativeMirrorStartWithFormat("Danny iPhone", isHevc = true, width = 1170, height = 2532))
            bridge.onNativeVideoFormat(isHevc = true, width = 1170, height = 2532)
            assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
            assertEquals(1, created.size)
            assertTrue(decoder.isRunning)

            val hlsUrl = "http://127.0.0.1:7000/master.m3u8"
            assertTrue(bridge.onNativeHlsUrl("Danny iPhone", hlsUrl, 12.5))
            val videoSessionId = coordinator.state.value.sessionId
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(hlsUrl, coordinator.state.value.activeMediaUrl)
            assertFalse("Mirror hardware decoder must be stopped before ExoPlayer starts", decoderRunningDuringHlsCallback)
            assertFalse(decoder.isRunning)
            assertTrue(created[0].released)
            assertTrue(decoder.hasAttachedSurface)
            assertEquals(listOf(hlsUrl to 12.5), hlsRequests)

            // Late mirror teardown/reset events must NOT kill the active YouTube HLS session
            bridge.onNativeMirrorEnded("airplay_mirror_stopped")
            bridge.onNativeMirrorEnded("airplay_mirror_reset")
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(videoSessionId, coordinator.state.value.sessionId)
            assertEquals(hlsUrl, coordinator.state.value.activeMediaUrl)
        } finally {
            decoder.release(clearCsd = true)
            scope.cancel()
        }
    }

    @Test
    fun raopTeardownReleasesAudioWhileControlConnectionStaysOpen() = withAudioBridge { bridge, coordinator ->
        bridge.onNativeRaopAudio(2, byteArrayOf(1), 0, 11)
        assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
        bridge.onNativeAudioFlush()
        assertTrue(coordinator.state.value.isBusy)
        bridge.onNativeRaopAudioEnded(11)
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertNull(coordinator.state.value.activeCaster)
        assertFalse(coordinator.state.value.isBusy)
    }

    @Test
    fun raopTimeoutAndLateStopRespectTheCurrentStream() = withAudioBridge { bridge, coordinator ->
        bridge.onNativeRaopAudio(2, byteArrayOf(1), 0, 11)
        bridge.onNativeRaopAudio(2, byteArrayOf(2), 1, 12)
        bridge.onNativeRaopAudioEnded(11)
        bridge.expireIdleAudio(System.nanoTime())
        assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
        bridge.expireIdleAudio(System.nanoTime() + 31_000_000_000L)
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        bridge.onNativeRaopAudio(2, byteArrayOf(3), 2, 12)
        assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
        assertTrue(bridge.onNativeMirrorStart("private sender"))
        bridge.onNativeRaopAudioEnded(12)
        assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
        assertTrue(bridge.onNativeHlsUrl("private sender", "https://example.org/live.m3u8", 0.0))
        bridge.onNativeRaopAudioEnded(12)
        bridge.expireIdleAudio(System.nanoTime() + 31_000_000_000L)
        assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
    }

    private fun withAudioBridge(test: (UxPlayBridge, CastSessionCoordinator) -> Unit) {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val decoder = LowLatencySurfaceDecoder()
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val bridge = UxPlayBridge(coordinator, decoder, LowLatencyAudioSink(), null, { _, _ -> })
            test(bridge, coordinator)
        } finally {
            decoder.release(clearCsd = true)
            scope.cancel()
        }
    }

    @Test
    fun earlyScreenAudioWaitsForVideoAndRetiredPacketsDoNotPreemptDirect() = withAudioBridge { bridge, coordinator ->
        bridge.onNativeRaopAudio(8, byteArrayOf(1), 0, 2, mediaId = 12, usingScreen = true)
        assertEquals(CastState.IDLE, coordinator.state.value.state)
        assertTrue(bridge.onNativeMirrorStartWithFormat("phone", false, 0, 0, mediaId = 12))
        bridge.onNativeRaopAudio(8, byteArrayOf(1), 0, 2, mediaId = 12, usingScreen = true)
        bridge.disconnectCurrent("preempted_by_qsd")
        coordinator.requestQsdSession(com.quickscreen.tv.coordinator.IncomingQsdSession("id", "PC", listOf("h264"), "mirror"))
        bridge.onNativeRaopAudio(8, byteArrayOf(1), 0, 2, mediaId = 12)
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
    }


    @Test
    fun newAudioStreamCanPreemptDirect() = withAudioBridge { bridge, coordinator ->
        coordinator.requestQsdSession(com.quickscreen.tv.coordinator.IncomingQsdSession("id", "PC", listOf("h264"), "mirror"))
        assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
        bridge.onNativeRaopAudio(1, byteArrayOf(0, 0, 0, 0), 0, 1)
        assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
    }

    @Test
    fun onlySameConnectionCanUpgradeLockedAudioToMirror() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val decoder = LowLatencySurfaceDecoder()
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(security = SecurityConfig(preemptionPolicy = "first_locked")), scope)
            val bridge = UxPlayBridge(coordinator, decoder, LowLatencyAudioSink(), null, { _, _ -> })
            bridge.onNativeRaopAudio(8, byteArrayOf(1), 0, 1, mediaId = 101)
            assertEquals(CastState.CASTING_AP_AUDIO, coordinator.state.value.state)
            assertFalse(bridge.onNativeMirrorStartWithFormat("phone", false, 0, 0, mediaId = 102))
            assertTrue(bridge.onNativeMirrorStartWithFormat("phone", false, 0, 0, mediaId = 101))
            bridge.onNativeMirrorEnded("late", mediaId = 102)
            assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
        } finally {
            decoder.release(clearCsd = true)
            scope.cancel()
        }
    }

    @Test
    fun lateMirrorEndLeavesDirectDecoderRunning() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val decoder = LowLatencySurfaceDecoder(surfaceValidator = { true }).apply {
            decoderCodecFactoryForTest = { FakeDecoderCodec(failEnhanced = false, failBaseline = false) }
        }
        try {
            val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
            val bridge = UxPlayBridge(coordinator, decoder, LowLatencyAudioSink(), null, { _, _ -> })
            decoder.attachSurfaceForTest(allocateStubSurface())
            assertTrue(bridge.onNativeMirrorStartWithFormat("phone", false, 1920, 1080))
            bridge.onNativeVideoFormat(false, 1920, 1080)
            coordinator.requestQsdSession(com.quickscreen.tv.coordinator.IncomingQsdSession("id", "PC", listOf("h264"), "mirror"))
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
            bridge.disconnectCurrent("preempted_by_qsd")
            decoder.updateStreamFormat("video/avc", 1280, 720)
            assertTrue("QSD decoder started", decoder.isRunning)
            bridge.onNativeMirrorEnded("late...")
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
            assertTrue("QSD decoder should keep running", decoder.isRunning)
        } finally {
            decoder.release(clearCsd = true)
            scope.cancel()
        }
    }

    @Test
    fun uxPlayBridgeStandaloneMirrorEndedTransitionsCoordinatorToIdle() {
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
            assertTrue(bridge.onNativeMirrorStartWithFormat("Danny iPhone", isHevc = false, width = 1080, height = 1920))
            bridge.onNativeVideoFormat(isHevc = false, width = 1080, height = 1920)
            assertEquals(CastState.CASTING_AP_MIRROR, coordinator.state.value.state)
            assertTrue(decoder.isRunning)

            bridge.onNativeMirrorEnded("airplay_mirror_stopped")
            assertEquals(CastState.IDLE, coordinator.state.value.state)
            assertFalse(decoder.isRunning)
            assertTrue(created[0].released)
            assertTrue(decoder.hasAttachedSurface)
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
    fun inferInitialStreamMimeTypeDetectsYoukuHlsM3u8DashAndProgressiveUrls() {
        // Youku extensionless HLS playlist path
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://pl-ali.youku.com/playlist/m3u8?vid=XNjQ0ODk2&type=hd2&ups_ts=1735000000"),
        )
        // Literal .m3u8 extension (case-insensitive, with/without query)
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/live/master.M3U8?token=abc"),
        )
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/live/index.m3u8"),
        )
        // Query-parameter HLS hints
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/play?vid=123&format=m3u8&sign=xyz"),
        )
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/play?stream_type=hls"),
        )
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/play?mime=application%2Fvnd.apple.mpegurl"),
        )
        // Path containing m3u8 without direct container extension
        assertEquals(
            MimeTypes.APPLICATION_M3U8,
            inferInitialStreamMimeType("https://cdn.example.com/hls_m3u8_stream/1080p?sig=1"),
        )
        // Path containing m3u8 but ending in a direct container extension must stay progressive
        assertNull(
            inferInitialStreamMimeType("https://cdn.example.com/m3u8_proxy/video.mp4?sig=1"),
        )
        // DASH (.mpd, /mpd, query format=mpd)
        assertEquals(
            MimeTypes.APPLICATION_MPD,
            inferInitialStreamMimeType("https://cdn.example.com/dash/manifest.mpd?token=1"),
        )
        assertEquals(
            MimeTypes.APPLICATION_MPD,
            inferInitialStreamMimeType("https://cdn.example.com/stream/mpd?id=42"),
        )
        assertEquals(
            MimeTypes.APPLICATION_MPD,
            inferInitialStreamMimeType("https://cdn.example.com/stream?format=mpd"),
        )
        // Progressive MP4 and opaque CDN URLs -> null (auto-extractor)
        assertNull(inferInitialStreamMimeType("https://cdn.example.com/video/movie.mp4?auth=secret"))
        assertNull(inferInitialStreamMimeType("https://cdn.example.com/opaque/8a7f9c2e1b"))
        assertNull(inferInitialStreamMimeType("   "))
    }

    @Test
    fun sanitizeMediaUrlForLogRedactsQueryAndFragmentTokens() {
        assertEquals(
            "https://pl-ali.youku.com/playlist/m3u8?[redacted]",
            sanitizeMediaUrlForLog("https://pl-ali.youku.com/playlist/m3u8?vid=X123&ups_ts=999&utid=secret"),
        )
        assertEquals(
            "https://cdn.example.com/video.mp4?[redacted]",
            sanitizeMediaUrlForLog("https://cdn.example.com/video.mp4#token=secret"),
        )
        assertEquals(
            "https://cdn.example.com/video.mp4?[redacted]",
            sanitizeMediaUrlForLog("https://cdn.example.com/video.mp4?a=1#b=2"),
        )
        assertEquals(
            "https://cdn.example.com/video.mp4",
            sanitizeMediaUrlForLog("https://cdn.example.com/video.mp4"),
        )
        assertEquals("", sanitizeMediaUrlForLog("   "))
    }

    @Test
    fun resolvePlayerErrorOutcomeRetriesContainerMimeFallbacksBeforeAutoExit() {
        // Progressive (null) fails with container unsupported -> switch to HLS
        val step1 = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = false,
            errorCodeName = "ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED",
            currentMimeType = null,
            triedMimeTypes = setOf(null),
        )
        assertEquals(
            PlayerErrorOutcome.RetryWithMimeType(
                mimeType = MimeTypes.APPLICATION_M3U8,
                osdHint = "正在切换 HLS 流媒体模式重试…",
            ),
            step1,
        )

        // HLS fails with manifest malformed -> switch to DASH
        val step2 = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = false,
            errorCodeName = "ERROR_CODE_PARSING_MANIFEST_MALFORMED",
            currentMimeType = MimeTypes.APPLICATION_M3U8,
            triedMimeTypes = setOf(null, MimeTypes.APPLICATION_M3U8),
        )
        assertEquals(
            PlayerErrorOutcome.RetryWithMimeType(
                mimeType = MimeTypes.APPLICATION_MPD,
                osdHint = "正在切换 DASH 流媒体模式重试…",
            ),
            step2,
        )

        // All 3 tried -> AutoExit
        val step3 = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = false,
            errorCodeName = "ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED",
            currentMimeType = MimeTypes.APPLICATION_MPD,
            triedMimeTypes = setOf(null, MimeTypes.APPLICATION_M3U8, MimeTypes.APPLICATION_MPD),
        )
        assertTrue(step3 is PlayerErrorOutcome.AutoExit)
        val exit = step3 as PlayerErrorOutcome.AutoExit
        assertEquals("player_error:ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED", exit.reason)
        assertTrue(exit.errorToast.contains("ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED"))
        assertTrue(exit.errorToast.contains("已自动返回待机"))

        // Initial HLS fails with container malformed -> falls back to progressive (null)
        val hlsToProgressive = resolvePlayerErrorOutcome(
            retriedWithStrictAvc = false,
            errorCodeName = "ERROR_CODE_PARSING_CONTAINER_MALFORMED",
            currentMimeType = MimeTypes.APPLICATION_M3U8,
            triedMimeTypes = setOf(MimeTypes.APPLICATION_M3U8),
        )
        assertEquals(
            PlayerErrorOutcome.RetryWithMimeType(
                mimeType = null,
                osdHint = "正在切换直连封装模式重试…",
            ),
            hlsToProgressive,
        )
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

    @Test
    fun mediaTekSeamlessCodecAdaptationRejectsFormatChangeAndAllowsIdenticalFormat() {
        assertTrue(shouldDisableSeamlessCodecAdaptation("OMX.MTK.VIDEO.DECODER.AVC"))
        assertTrue(shouldDisableSeamlessCodecAdaptation("omx.mtk.video.decoder.hevc"))
        assertFalse(shouldDisableSeamlessCodecAdaptation("OMX.google.h264.decoder"))
        assertFalse(shouldDisableSeamlessCodecAdaptation("c2.android.avc.decoder"))
        assertFalse(shouldDisableSeamlessCodecAdaptation("OMX.qcom.video.decoder.avc"))

        // MTK AVC/HEVC: identical dimensions and codecs can be reused
        assertTrue(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.MTK.VIDEO.DECODER.AVC",
                oldWidth = 1920,
                oldHeight = 1080,
                oldCodecs = "avc1.640028",
                newWidth = 1920,
                newHeight = 1080,
                newCodecs = "avc1.640028",
            ),
        )
        assertTrue(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.MTK.VIDEO.DECODER.HEVC",
                oldWidth = 1920,
                oldHeight = 1080,
                oldCodecs = "hvc1.1.6.L120.90",
                newWidth = 1920,
                newHeight = 1080,
                newCodecs = "hvc1.1.6.L120.90",
            ),
        )

        // MTK AVC/HEVC: any change in width, height, or codecs forces recreate
        assertFalse(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.MTK.VIDEO.DECODER.AVC",
                oldWidth = 640,
                oldHeight = 360,
                oldCodecs = "avc1.4d401e",
                newWidth = 1920,
                newHeight = 1080,
                newCodecs = "avc1.4d401e",
            ),
        )
        assertFalse(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.MTK.VIDEO.DECODER.AVC",
                oldWidth = 1920,
                oldHeight = 1080,
                oldCodecs = "avc1.4d4028",
                newWidth = 1920,
                newHeight = 720,
                newCodecs = "avc1.4d4028",
            ),
        )
        assertFalse(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.MTK.VIDEO.DECODER.HEVC",
                oldWidth = 1920,
                oldHeight = 1080,
                oldCodecs = "hvc1.1.6.L120.90",
                newWidth = 1920,
                newHeight = 1080,
                newCodecs = "hvc1.1.6.L123.90",
            ),
        )

        // Non-MTK codecs allow standard seamless adaptive reuse
        assertTrue(
            canReuseVideoDecoderOnFormatChange(
                codecName = "OMX.google.h264.decoder",
                oldWidth = 640,
                oldHeight = 360,
                oldCodecs = "avc1.4d401e",
                newWidth = 1920,
                newHeight = 1080,
                newCodecs = "avc1.640028",
            ),
        )
    }

    @Test
    fun videoPlaybackStateReportAndEffectiveAirPlayRateHandleBufferingPausedAndPlaying() {
        val buffering = buildVideoPlaybackStateReport(
            playWhenReady = true,
            isPlaying = false,
            playbackState = Player.STATE_BUFFERING,
            currentPositionMs = -500L,
            durationMs = -1L,
        )
        assertEquals(
            VideoPlaybackStateReport(
                playWhenReady = true,
                isPlaying = false,
                isReady = false,
                isBuffering = true,
                positionMs = 0L,
                durationMs = 0L,
            ),
            buffering,
        )
        assertEquals(
            1.0f,
            computeEffectiveAirPlayRate(buffering.playWhenReady, buffering.isPlaying, buffering.isBuffering),
            1e-4f,
        )

        val pausedWhileBuffering = buildVideoPlaybackStateReport(
            playWhenReady = false,
            isPlaying = false,
            playbackState = Player.STATE_BUFFERING,
            currentPositionMs = 15_000L,
            durationMs = 300_000L,
        )
        assertFalse(pausedWhileBuffering.isReady)
        assertTrue(pausedWhileBuffering.isBuffering)
        assertEquals(
            0.0f,
            computeEffectiveAirPlayRate(
                pausedWhileBuffering.playWhenReady,
                pausedWhileBuffering.isPlaying,
                pausedWhileBuffering.isBuffering,
            ),
            1e-4f,
        )

        val playing = buildVideoPlaybackStateReport(
            playWhenReady = true,
            isPlaying = true,
            playbackState = Player.STATE_READY,
            currentPositionMs = 42_000L,
            durationMs = 300_000L,
        )
        assertTrue(playing.isReady)
        assertFalse(playing.isBuffering)
        assertEquals(
            1.0f,
            computeEffectiveAirPlayRate(playing.playWhenReady, playing.isPlaying, playing.isBuffering),
            1e-4f,
        )

        val pausedReady = buildVideoPlaybackStateReport(
            playWhenReady = false,
            isPlaying = false,
            playbackState = Player.STATE_READY,
            currentPositionMs = 42_000L,
            durationMs = 300_000L,
        )
        assertTrue(pausedReady.isReady)
        assertFalse(pausedReady.isBuffering)
        assertEquals(
            0.0f,
            computeEffectiveAirPlayRate(pausedReady.playWhenReady, pausedReady.isPlaying, pausedReady.isBuffering),
            1e-4f,
        )
    }

    @Test
    fun uxPlayBridgePreservesEarlyHlsRateAndScrubPerSessionAndClearsAfterConsume() {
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

            assertTrue(bridge.onNativeHlsUrl("Danny iPhone", "http://127.0.0.1:7000/master.m3u8", 0.0))
            val sid1 = coordinator.state.value.sessionId!!

            // Nothing pending before any rate/scrub arrives
            assertNull(bridge.consumePendingHlsTransportState(sid1))

            // Early rate and scrub arrive before ExoPlayer attaches its Flow collector
            bridge.onNativeHlsRate(0.0f)
            bridge.onNativeHlsScrub(37.5)

            // Isolated by sessionId
            assertNull(bridge.consumePendingHlsTransportState("wrong-session-id"))

            // First consume returns both pending fields
            val consumed = bridge.consumePendingHlsTransportState(sid1)
            assertEquals(
                PendingHlsTransportState(
                    sessionId = sid1,
                    desiredRate = 0.0f,
                    scrubPositionMs = 37_500L,
                ),
                consumed,
            )

            // Cleared after consumption
            assertNull(bridge.consumePendingHlsTransportState(sid1))

            // Subsequent commands before a new session still track cleanly and clear on stop
            bridge.onNativeHlsRate(1.0f)
            bridge.onNativeHlsStop()
            assertNull(bridge.consumePendingHlsTransportState(sid1))
        } finally {
            scope.cancel()
        }
    }

    @Test
    @OptIn(UnstableApi::class)
    fun defaultTsPayloadReaderFlagsDisablesAccessUnitDetectionAndNonIdrKeyframes() {
        val flags = defaultTsPayloadReaderFlags()
        assertEquals(0, flags)
        assertEquals(0, flags and DefaultTsPayloadReaderFactory.FLAG_DETECT_ACCESS_UNITS)
        assertEquals(0, flags and DefaultTsPayloadReaderFactory.FLAG_ALLOW_NON_IDR_KEYFRAMES)
    }

    @Test
    fun shouldUseSetOutputSurfaceWorkaroundMatchesLegacyMtkDecodersOnly() {
        assertTrue(shouldUseSetOutputSurfaceWorkaround("OMX.MTK.VIDEO.DECODER.AVC"))
        assertTrue(shouldUseSetOutputSurfaceWorkaround("OMX.MTK.VIDEO.DECODER.HEVC"))
        assertTrue(shouldUseSetOutputSurfaceWorkaround("  omx.mtk.video.decoder.avc  "))
        assertFalse(shouldUseSetOutputSurfaceWorkaround("OMX.google.h264.decoder"))
        assertFalse(shouldUseSetOutputSurfaceWorkaround("c2.android.avc.decoder"))
        assertFalse(shouldUseSetOutputSurfaceWorkaround("OMX.qcom.video.decoder.avc"))
    }

    @Test
    fun selectSoftwareSafeVideoTrackIndicesPrefersMod16Between360pAnd720pWithFallbacks() {
        val youtubeLadder = listOf(
            854 to 480,
            426 to 240,
            640 to 360,
            256 to 144,
            1280 to 720,
            1920 to 1080,
        )
        assertEquals(listOf(2, 4), selectSoftwareSafeVideoTrackIndices(youtubeLadder))

        // Fallback to mod-16 <= 720p (e.g. only 256x144 is mod-16 <= 720p alongside non-mod-16 & 1080p)
        val lowResFallback = listOf(
            854 to 480,
            426 to 240,
            256 to 144,
            1920 to 1080,
        )
        assertEquals(listOf(2), selectSoftwareSafeVideoTrackIndices(lowResFallback))

        // Fallback to any mod-16 (e.g. only 1920x1080 is mod-16)
        val highResFallback = listOf(
            854 to 480,
            426 to 240,
            1920 to 1080,
        )
        assertEquals(listOf(2), selectSoftwareSafeVideoTrackIndices(highResFallback))

        // Empty when no tracks are valid mod-16
        assertEquals(
            emptyList<Int>(),
            selectSoftwareSafeVideoTrackIndices(listOf(854 to 480, 426 to 240, 0 to 360, -1 to -1)),
        )
    }

    @Test
    fun hasPostFirstFrameVideoFreezeDetectsStalledFramesAfterThreshold() {
        assertTrue(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 4_500L, renderedFrameDelta = 0))
        assertTrue(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 6_000L, renderedFrameDelta = 0))
        assertTrue(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 4_500L, renderedFrameDelta = -1))
        assertFalse(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 4_499L, renderedFrameDelta = 0))
        assertFalse(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 4_500L, renderedFrameDelta = 1))
        assertFalse(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 10_000L, renderedFrameDelta = 30))
        assertFalse(hasPostFirstFrameVideoFreeze(positionAdvanceMs = 0L, renderedFrameDelta = 0))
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

    @Test
    fun diagnosticsDisplaysOnlyRecognizedSenderEncoderLabels() {
        fun label(json: String): String {
            val stats = com.quickscreen.tv.ui.parseQsdReceiverStatsJson(json)
            return com.quickscreen.tv.ui.videoEncoderLabel(stats?.encoder)
        }
        assertEquals("硬编", label("""{"encoder":"hardware"}"""))
        assertEquals("软编", label("""{"encoder":"software"}"""))
        assertEquals("编码未知", label("""{"encoder":"arbitrary device info"}"""))
        assertEquals("编码未知", label("""{"encoder":{}}"""))
        assertEquals("编码未知", label("""{"selected_codec":"h265","client_platform":"macos"}"""))
    }

    @Test
    fun diagnosticsHudParsesQsdStatsCpuBitrateQualityAndApplePlatform() {
        val rawQsd = """
            {
              "session_id": "sess-abc",
              "client_name": "Danny-PC",
              "client_ip": "192.168.8.105",
              "client_platform": "windows",
              "transport": "udp",
              "selected_codec": "h265",
              "mode": "extend",
              "width": 3840,
              "height": 2160,
              "target_fps": 60,
              "rtt_ms": 3.2,
              "rtt_jitter_ms": 0.6,
              "rx_video_bytes": 4500000,
              "rx_audio_bytes": 192000,
              "rx_video_frames": 60,
              "nack_sent_packets": 1,
              "force_idr_count": 0
            }
        """.trimIndent()
        val parsed = com.quickscreen.tv.ui.parseQsdReceiverStatsJson(rawQsd)
        assertTrue(parsed != null)
        assertEquals("192.168.8.105", parsed!!.clientIp)
        assertEquals("windows", parsed.clientPlatform)
        assertEquals("udp", parsed.transport)
        assertEquals(3.2, parsed.rttMs!!, 0.01)
        assertEquals(4_500_000L, parsed.rxVideoBytes)

        // CPU parsers (/proc/stat and /proc/self/stat)
        val s1 = com.quickscreen.tv.ui.parseProcStatCpuLine("cpu  100 20 30 850 0 0 0 0")
        val s2 = com.quickscreen.tv.ui.parseProcStatCpuLine("cpu  200 20 80 1100 0 0 0 0")
        assertEquals(38, com.quickscreen.tv.ui.computeSystemCpuUsagePct(s1, s2))

        val procLine = "12345 (quickscreen.tv) S 1 1 1 0 -1 4194368 100 0 0 0 150 50 0 0 20 0 8 0"
        assertEquals(200L, com.quickscreen.tv.ui.parseProcSelfStatTicks(procLine))
        val appPct = com.quickscreen.tv.ui.computeProcessCpuUsagePct(
            prev = com.quickscreen.tv.ui.ProcSelfCpuSample(procTicks = 200L, wallMs = 1_000L),
            cur = com.quickscreen.tv.ui.ProcSelfCpuSample(procTicks = 280L, wallMs = 2_000L),
            coreCount = 4,
            clockTicksPerSec = 100L,
        )
        assertEquals(20, appPct)

        // Bitrate delta calculation (2,500,000 bytes in 1000ms = 20.00 Mbps)
        assertEquals(20.0, com.quickscreen.tv.ui.computeBitrateMbps(2_500_000L, 1_000L), 0.01)
        assertEquals("20.00 Mbps", com.quickscreen.tv.ui.formatMbps(20.0))
        assertEquals("500 kbps", com.quickscreen.tv.ui.formatMbps(0.5))

        // Network quality rating tiers
        assertEquals(
            com.quickscreen.tv.ui.NetworkQualityTier.EXCELLENT,
            com.quickscreen.tv.ui.evaluateNetworkQuality(false, 4.2, 0.8, 0L, 0L, -52),
        )
        assertEquals(
            com.quickscreen.tv.ui.NetworkQualityTier.GOOD,
            com.quickscreen.tv.ui.evaluateNetworkQuality(false, 22.0, 5.0, 1L, 0L, -65),
        )
        assertEquals(
            com.quickscreen.tv.ui.NetworkQualityTier.FAIR,
            com.quickscreen.tv.ui.evaluateNetworkQuality(false, 42.0, 8.0, 2L, 0L, -68),
        )
        assertEquals(
            com.quickscreen.tv.ui.NetworkQualityTier.POOR,
            com.quickscreen.tv.ui.evaluateNetworkQuality(false, 90.0, 28.0, 10L, 4L, -82),
        )
        assertEquals(
            com.quickscreen.tv.ui.NetworkQualityTier.POOR,
            com.quickscreen.tv.ui.evaluateNetworkQuality(true, 2.0, 0.5, 0L, 0L, -45),
        )

        // Platform labels
        assertEquals("macOS", com.quickscreen.tv.ui.formatPlatformLabel("macos"))
        assertEquals("Windows", com.quickscreen.tv.ui.formatPlatformLabel("windows"))
        assertEquals("iOS (iPhone16,2)", com.quickscreen.tv.airplay.inferApplePlatformLabel("iPhone16,2"))
        assertEquals("iPadOS (iPad14,3)", com.quickscreen.tv.airplay.inferApplePlatformLabel("iPad14,3"))
        assertEquals("macOS (Mac15,6)", com.quickscreen.tv.airplay.inferApplePlatformLabel("Mac15,6"))

        // Decode latency tracker
        val tracker = com.quickscreen.tv.media.DecodeLatencyTracker()
        tracker.recordEnqueue(ptsUs = 16_666L, nowNs = 1_000_000_000L)
        val dec1 = tracker.recordDequeue(ptsUs = 16_666L, nowNs = 1_008_500_000L)
        assertTrue(dec1 != null)
        assertEquals(8.5, dec1!!, 0.01)
        assertEquals(8.5, tracker.avgDecodeMs, 0.01)
        tracker.recordEnqueue(ptsUs = 33_333L, nowNs = 1_016_666_000L)
        tracker.recordEnqueue(ptsUs = 50_000L, nowNs = 1_035_666_000L)
        assertTrue(tracker.frameIntervalJitterMs > 0.0)
    }

    @Test
    fun wallpaperCrossfadeAlphasAvoidCoverMidpointDipAndDissolveContainEvenly() {
        // Endpoints & clamping
        val start = computeWallpaperCrossfadeAlphas(progress = -0.2f, fitMode = "cover")
        assertEquals(1f, start.outgoingAlpha, 1e-4f)
        assertEquals(0f, start.incomingAlpha, 1e-4f)

        val end = computeWallpaperCrossfadeAlphas(progress = 1.4f, fitMode = "cover")
        assertEquals(0f, end.outgoingAlpha, 1e-4f)
        assertEquals(1f, end.incomingAlpha, 1e-4f)

        // Cover full-bleed midpoint: cubic hold-out keeps composite coverage > 90% (no black flash dip)
        val coverMid = computeWallpaperCrossfadeAlphas(progress = 0.5f, fitMode = "cover", incomingIsFullBleedImage = true)
        assertEquals(0.875f, coverMid.outgoingAlpha, 1e-4f)
        assertEquals(0.5f, coverMid.incomingAlpha, 1e-4f)
        val compositeCoverage = coverMid.incomingAlpha + coverMid.outgoingAlpha * (1f - coverMid.incomingAlpha)
        assertTrue("expected >90% composite opacity at midpoint, got $compositeCoverage", compositeCoverage > 0.90f)

        // Contain mode: linear dissolve so non-overlapping aspect-ratio margins fade evenly
        val containMid = computeWallpaperCrossfadeAlphas(progress = 0.5f, fitMode = "contain", incomingIsFullBleedImage = true)
        assertEquals(0.5f, containMid.outgoingAlpha, 1e-4f)
        assertEquals(0.5f, containMid.incomingAlpha, 1e-4f)

        // Built-in gradient fallback also uses linear dissolve
        val gradientMid = computeWallpaperCrossfadeAlphas(progress = 0.5f, fitMode = "cover", incomingIsFullBleedImage = false)
        assertEquals(0.5f, gradientMid.outgoingAlpha, 1e-4f)
        assertEquals(0.5f, gradientMid.incomingAlpha, 1e-4f)
    }

    @Test
    fun wallpaperCrossfadeStateReducerGatesLocalDecodeAndHandlesOverwriteAndRapidSwitches() {
        val tempDir = Files.createTempDirectory("qs-wp-fade-test").toFile()
        try {
            val fileA = File(tempDir, "a.jpg").apply { writeBytes(byteArrayOf(1, 2, 3, 4)) }
            val fileB = File(tempDir, "b.jpg").apply { writeBytes(byteArrayOf(5, 6, 7, 8, 9)) }
            val fileC = File(tempDir, "c.jpg").apply { writeBytes(byteArrayOf(10, 11, 12)) }

            val specA = resolveWallpaperSlideSpec("media/a.jpg", tempDir)
            val specB = resolveWallpaperSlideSpec("media/b.jpg", tempDir)
            val specC = resolveWallpaperSlideSpec("media/c.jpg", tempDir)
            val specBuiltin = resolveWallpaperSlideSpec("builtin://default", tempDir)

            assertTrue(specA.localFile != null)
            assertNull(specBuiltin.localFile)

            // 1. Same slideKey is a no-op
            var state = WallpaperCrossfadeState(active = specA)
            val (sameState, sameStart) = reduceWallpaperTargetChanged(state, specA)
            assertEquals(state, sameState)
            assertFalse(sameStart)

            // 2. Local file B stages into pending first (zero black flash while Coil decodes)
            val (stagedB, startBNow) = reduceWallpaperTargetChanged(state, specB)
            assertFalse(startBNow)
            assertEquals(specA.slideKey, stagedB.active.slideKey)
            assertNull(stagedB.outgoing)
            assertEquals(specB.slideKey, stagedB.pending?.slideKey)
            assertEquals(0, stagedB.fadeGen)

            // Unrelated ready key is ignored
            val (ignoredReady, ignoredStart) = reduceWallpaperDecodeFinished(stagedB, "wrong-key")
            assertEquals(stagedB, ignoredReady)
            assertFalse(ignoredStart)

            // Once B decodes, B promotes to active, A moves to outgoing, fadeGen increments
            val (fadingB, fadeBStarted) = reduceWallpaperDecodeFinished(stagedB, specB.slideKey)
            assertTrue(fadeBStarted)
            assertEquals(specB.slideKey, fadingB.active.slideKey)
            assertEquals(specA.slideKey, fadingB.outgoing?.slideKey)
            assertNull(fadingB.pending)
            assertEquals(1, fadingB.fadeGen)

            // 3. Rapid switch to C while A->B is mid-fade stages C without losing active=B
            val (midSwitchC, startCNow) = reduceWallpaperTargetChanged(fadingB, specC)
            assertFalse(startCNow)
            assertEquals(specB.slideKey, midSwitchC.active.slideKey)
            assertEquals(specC.slideKey, midSwitchC.pending?.slideKey)

            // C becomes ready before A->B finishes: outgoing becomes B, active becomes C, fadeGen=2
            val (fadingC, fadeCStarted) = reduceWallpaperDecodeFinished(midSwitchC, specC.slideKey)
            assertTrue(fadeCStarted)
            assertEquals(specC.slideKey, fadingC.active.slideKey)
            assertEquals(specB.slideKey, fadingC.outgoing?.slideKey)
            assertEquals(2, fadingC.fadeGen)

            // Stale completion for fadeGen=1 must NOT clear outgoing for fadeGen=2
            val afterStaleFinish = reduceWallpaperFadeFinished(fadingC, completedFadeGen = 1)
            assertEquals(specB.slideKey, afterStaleFinish.outgoing?.slideKey)

            // Matching completion for fadeGen=2 clears outgoing cleanly
            val settledC = reduceWallpaperFadeFinished(fadingC, completedFadeGen = 2)
            assertEquals(specC.slideKey, settledC.active.slideKey)
            assertNull(settledC.outgoing)
            assertNull(settledC.pending)

            // 4. Switching to built-in gradient starts immediately without pending decode wait
            val (fadingBuiltin, startBuiltinNow) = reduceWallpaperTargetChanged(settledC, specBuiltin)
            assertTrue(startBuiltinNow)
            assertEquals(specBuiltin.slideKey, fadingBuiltin.active.slideKey)
            assertEquals(specC.slideKey, fadingBuiltin.outgoing?.slideKey)
            assertNull(fadingBuiltin.pending)
            assertEquals(3, fadingBuiltin.fadeGen)

            // 5. Overwriting same file path with new size/mtime produces a new slideKey and triggers fade
            fileC.writeBytes(byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12))
            fileC.setLastModified(fileC.lastModified() + 5_000L)
            val specCOverwritten = resolveWallpaperSlideSpec("media/c.jpg", tempDir)
            assertNotEquals(specC.slideKey, specCOverwritten.slideKey)
            val (stagedOverwrite, _) = reduceWallpaperTargetChanged(settledC, specCOverwritten)
            assertEquals(specCOverwritten.slideKey, stagedOverwrite.pending?.slideKey)
        } finally {
            tempDir.deleteRecursively()
        }
    }
}
