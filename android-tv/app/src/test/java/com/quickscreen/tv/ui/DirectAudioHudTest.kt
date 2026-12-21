package com.quickscreen.tv.ui

import com.quickscreen.tv.media.DirectAudioSnapshot
import org.junit.Assert.*
import org.junit.Test

class DirectAudioHudTest {
    private val playing = DirectAudioSnapshot(
        positionMs = 1000, queuedMs = 24, ageMs = 5, muted = false, signal = true,
        underruns = 3, writeErrors = 2, fallback = true,
    )

    @Test fun compressedRateIsFromWireCountersAndResetsBetweenSessions() {
        val hud = DirectAudioHud()
        val raw = """
            {"session_id":"first","transport":"udp","audio_transport":"udp","audio_codec":"opus",
            "rx_audio_wire_bytes":16000,"rx_audio_wire_frames":50,"rx_audio_bytes":192000,
            "audio_decode_errors":2,"audio_decode_us":753,"audio_gaps":8,"rx_audio_late":3,
            "rx_audio_reordered":5,"rx_audio_plc":7,"audio_jitter_us":2100,"audio_jitter_buffer_ms":30}
        """
        val first = requireNotNull(parseQsdReceiverStatsJson(raw))
        assertFalse(hud.rows(first, playing, 70, 0).toString().contains("128 kbps"))
        val second = requireNotNull(parseQsdReceiverStatsJson(raw.replace("16000", "32000").replace(":50,", ":100,")))
        val text = hud.rows(second, playing, 70, 1000).toString()
        for (label in listOf("独立 UDP","Opus","128 kbps","50 包/s","画面落后约 70 ms","缓冲 24 ms","兼容",
            "解码 0.8 ms","间断 8","解码失败 2","欠载 3","写入失败 2","迟到 3","重排 5","PLC 7","抖动 2.1 ms","上限 30 ms")) {
            assertTrue("$label in $text", text.contains(label))
        }
        assertFalse(text.contains("1536 kbps"))
        assertFalse(hud.rows(second.copy(sessionId = "next"), playing, null, 2000).toString().contains("kbps"))
    }

    @Test fun noSenderMetadataOrStalePlaybackAndLegacyTransportStaysDistinct() {
        val hud = DirectAudioHud()
        val legacy = QsdReceiverStats(sessionId = "a", transport = "udp")
        val rows = hud.rows(legacy, playing.copy(ageMs = 900), 60, 0).toString()
        assertTrue(rows.contains("旧版 · 通道未知"))
        assertFalse(rows.contains("独立 UDP"))
        assertTrue(rows.contains("音频中断"))
        assertFalse(rows.contains("画面落后"))
        val unknown = parseQsdReceiverStatsJson("""{"audio_transport":"Eve","audio_codec":"Alice","audio_gaps":{},"rx_audio_plc":-1}""")
        val safe = hud.rows(unknown, null, null, 10).toString()
        assertFalse(safe.contains("Eve"))
        assertFalse(safe.contains("Alice"))
        val tls = parseQsdReceiverStatsJson("""{"audio_transport":"tls","audio_codec":"pcm16"}""")
        val waiting = hud.rows(tls, playing.copy(ageMs = null), null, 20).toString()
        assertTrue(waiting.contains("独立 TLS"))
        assertTrue(waiting.contains("PCM16"))
        assertTrue(waiting.contains("等待首包"))
        assertTrue(hud.rows(tls, playing.copy(signal = false), null, 30).toString().contains("近静音"))
        assertTrue(hud.rows(tls, playing.copy(muted = true), null, 40).toString().contains("已静音"))
    }

    @Test fun sourceTierAndBufferControllerAreIndependentOfThePcmOutput() {
        for ((hz, kbps) in listOf(16000 to 48, 24000 to 80, 32000 to 112, 48000 to 160)) {
            val stats = parseQsdReceiverStatsJson(
                """{"audio_codec":"opus","audio_sample_rate":$hz,"audio_target_kbps":$kbps,"audio_transport":"udp"}"""
            )
            val audio = playing.copy(pendingMs = 110, targetMs = 65, jitterMs = 5.1, speed = 1.05f)
            val text = DirectAudioHud().rows(stats, audio, 0, 0).toString()
            val tier = (hz / 1000).toString() + " kHz"
            for (label in listOf(tier, "目标 $kbps kbps", "队列 110 ms", "目标 65 ms", "波动 5.1 ms", "保调 1.05×")) {
                assertTrue("$label in $text", text.contains(label))
            }
            if (hz == 32000) assertTrue(text.contains("等效"))
            val fallback = DirectAudioHud().rows(stats, playing.copy(fixedRate = true), 0, 0).toString()
            assertTrue(fallback.contains("固定 1×"))
            assertTrue(DirectAudioHud().rows(stats, playing.copy(buffering = true), 0, 0).toString().contains("预缓冲"))
        }
    }

    @Test fun audioModeAndRateDoNotDependOnTheVideoPath() {
        for ((codec, transport, mode) in listOf(Triple("opus", "udp", "受限 VBR"), Triple("pcm16", "tls", "CBR"))) {
            val stats = requireNotNull(parseQsdReceiverStatsJson("""
                {"session_id":"A","transport":"udp","audio_transport":"$transport","audio_codec":"$codec",
                "rx_audio_wire_bytes":9500,"rx_audio_wire_frames":50,"audio_sample_rate":24000,"audio_target_kbps":80}
            """))
            val hud = DirectAudioHud()
            hud.rows(parseQsdReceiverStatsJson("""{"session_id":"A","rx_audio_wire_bytes":0,"rx_audio_wire_frames":0}"""), playing, 5, 0)
            val text = hud.rows(stats, playing, 5, 1000).toString()
            for (label in listOf(mode, "目标 80 kbps", "实收 76 kbps", "50 包/s")) {
                assertTrue("$label in $text", text.contains(label))
            }
        }
    }
}
