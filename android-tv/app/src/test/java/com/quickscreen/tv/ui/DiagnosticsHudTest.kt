package com.quickscreen.tv.ui

import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.junit.Assert.assertEquals
import org.junit.Test
import com.quickscreen.tv.coordinator.CastSessionSnapshot
import com.quickscreen.tv.coordinator.CastState
import org.junit.Assert.assertTrue

class DiagnosticsHudTest {
    @Test
    fun panelAndTypeShrinkTogetherAcrossTvDensitiesWithoutOverridingFontPreferences() {
        for (screen in listOf(Density(1f), Density(2f), Density(3f, 1.2f))) {
            val hud = diagnosticsHudDensity(screen)
            assertEquals(screen.fontScale, hud.fontScale, 0f)
            with(hud) {
                assertEquals(392f * screen.density, 560.dp.toPx(), 0.001f)
                assertEquals(8.4f * screen.density, 12.dp.toPx(), 0.001f)
                for (size in listOf(10.5.sp, 11.5.sp, 14.sp)) {
                    assertEquals(with(screen) { size.toPx() } * 0.7f, size.toPx(), 0.001f)
                }
            }
        }
    }

    private val active = CastSessionSnapshot(state = CastState.CASTING_QSD, sessionId = "A", mediaGeneration = 2)
    @Test fun directMediaPortsMayOnlyAppearOnTheLiveDebugSession() {
        val stats = parseQsdReceiverStatsJson("""
            {"session_id":"A","transport":"tcp_fallback","audio_transport":"udp",
            "video_sender":"192.168.1.2:3333","video_receiver":"192.168.1.3:9870",
            "audio_sender":"[2001:db8::1]:10000","audio_receiver":"[::1]:20000"}
        """)
        val sample = DirectMediaHud(active, stats)
        val rows = sample.rows(active, true).toMap()
        assertEquals("TCP/TLS · 源 192.168.1.2:3333 → 目的 192.168.1.3:9870", rows["视频链路"])
        assertEquals("UDP · 源 [2001:db8::1]:10000 → 目的 [::1]:20000", rows["音频链路"])
        assertTrue(sample.rows(active, false).isEmpty())
        for (state in CastState.entries.filter { it != CastState.CASTING_QSD }) {
            assertTrue(sample.rows(active.copy(state = state), true).isEmpty())
        }
        assertTrue(sample.rows(active.copy(mediaGeneration = 3), true).isEmpty())
        assertTrue(sample.rows(active.copy(sessionId = "B"), true).isEmpty())
        assertTrue("音频链路" !in sample.rows(active.copy(audioEnabled = false), true).toMap())
    }

    @Test fun directVideoProfileIsReportedSeparatelyFromNegotiationAndLegacyFieldsAreUnknown() {
        for ((quality, tier, mode) in listOf(Triple("smooth", "流畅", "abr"), Triple("hd", "高清", "cbr"), Triple("original", "超清原画", "vbr"))) {
            val stats = parseQsdReceiverStatsJson("""
                {"session_id":"A","transport":"udp","audio_transport":"tls","video_quality":"$quality",
                "video_fps":30,"video_target_kbps":22500,"video_limit_kbps":40000,"video_bitrate_mode":"$mode"}
            """)
            val rows = DirectMediaHud(active, stats).rows(active, true).toMap()
            assertEquals("$tier · ${mode.uppercase()} · 30 fps · 目标 22.50 Mbps · 初始协商 40.00 Mbps", rows["视频档位"])
            assertEquals("UDP · 源 未知 → 目的 未知", rows["视频链路"])
            assertEquals("TCP/TLS · 源 未知 → 目的 未知", rows["音频链路"])
        }
        for (raw in listOf(
            """{"session_id":"A","client_ip":"192.168.8.20","target_fps":24}""",
            """{"session_id":"A","video_sender":"https://me:token@private:1000","audio_sender":"user:1000",
               "video_receiver":"[not::ip]:3000","audio_receiver":"192.168.0.2:66000","video_quality":"Alice",
               "video_bitrate_mode":"Bob","video_target_kbps":-2,"video_fps":{},"video_limit_kbps":0,"transport":[]}""",
        )) {
            val stats = requireNotNull(parseQsdReceiverStatsJson(raw))
            val rows = DirectMediaHud(active, stats).rows(active, true).toMap()
            assertEquals("未知 · 源 未知 → 目的 未知", rows["视频链路"])
            assertEquals("未知 · 源 未知 → 目的 未知", rows["音频链路"])
            assertEquals("未知 · 模式未知 · 目标未知", rows["视频档位"])
        }
    }

    @Test fun directVideoRateNeedsTwoSamplesFromTheSameConnection() {
        val rate = DirectVideoRate()
        val first = QsdReceiverStats(sessionId = "A", rxVideoBytes = 99_000_000)
        val next = first.copy(rxVideoBytes = 100_000_000)
        assertEquals("采样中", rate.sample(active, first, 0))
        assertEquals("4.00 Mbps", rate.sample(active, next, 2000))
        assertEquals("0.00 Mbps", rate.sample(active, next, 3000))
        assertEquals("采样中", rate.sample(active, first, 4000))
        assertEquals("采样中", rate.sample(active.copy(mediaGeneration = 3), next, 5000))
        assertEquals("采样中", rate.sample(active.copy(state = CastState.RECONNECT_GRACE), first, 6000))
        assertEquals("采样中", rate.sample(active, next, 7000))
    }

    @Test fun airPlayAndDlnaOnlyShowMediaProtocolAndNeverExposeControlRelayOrSourceUrls() {
        val transport = com.quickscreen.tv.airplay.PlaybackTransport()
        val hls = androidx.media3.common.MimeTypes.APPLICATION_M3U8
        val dash = androidx.media3.common.MimeTypes.APPLICATION_MPD
        val type = androidx.media3.common.C.DATA_TYPE_MEDIA
        val video = androidx.media3.common.C.TRACK_TYPE_VIDEO
        transport.record(androidx.media3.common.C.DATA_TYPE_MANIFEST, video, "http", completed = true)
        assertEquals("HLS · 媒体协议未知", transport.label(hls))
        transport.record(type, video, "http", completed = false)
        assertEquals("HLS · 媒体请求 HTTP", transport.label(hls))
        transport.record(type, video, "https", completed = true)
        transport.record(type, androidx.media3.common.C.TRACK_TYPE_TEXT, "http", completed = true)
        assertEquals("HLS · 媒体响应 HTTPS", transport.label(hls))
        assertEquals("DASH · 媒体响应 HTTPS", transport.label(dash))
        assertEquals("媒体响应 HTTPS", transport.label(null))
        val unknown = com.quickscreen.tv.airplay.PlaybackTransport()
        unknown.record(type, video, "https://user@127.0.0.1:63463/master.m3u8?token=private", completed = true)
        assertEquals("媒体协议未知", unknown.label(null))
    }

    @Test fun ipv6EndpointsFitWithoutTruncatingPortsAndNeverBorrowFromPreviousSession() {
        val first = "[2001:db8:abcd:1234:5678:9876:abcd:fedc]:65535"
        val second = "[fe80:1234:5678:9abc:1234:5678:9abc:ffff%5]:9871"
        val stats = requireNotNull(parseQsdReceiverStatsJson("""
            {"session_id":"A","video_sender":"$first","video_receiver":"$second","transport":"udp",
            "audio_transport":"shared","audio_sender":"$first","audio_receiver":"$second"}
        """))
        val rows = DirectMediaHud(active, stats).rows(active, true).toMap()
        for (label in listOf("视频链路","音频链路")) {
            assertEquals(listOf("UDP · 源 $first", "→ 目的 $second"), rows[label]?.lines())
            val old = DirectMediaHud(active, stats.copy(sessionId = "other"))
            assertEquals("未知 · 源 未知 → 目的 未知", old.rows(active, true).toMap()[label])
        }
    }

    @Test fun unspecifiedSocketsAndMissingAudioTransportAreUnknown() {
        val stats = parseQsdReceiverStatsJson("""
            {"session_id":"A","transport":"udp","video_sender":"0.0.0.0:9870","video_receiver":"[::]:9871",
            "audio_sender":"[0000::0]:3000","audio_receiver":"[::0%5]:5000"}
        """)
        val rows = DirectMediaHud(active, stats).rows(active, true).toMap()
        assertEquals("UDP · 源 未知 → 目的 未知", rows["视频链路"])
        assertEquals("未知 · 源 未知 → 目的 未知", rows["音频链路"])
    }
}
