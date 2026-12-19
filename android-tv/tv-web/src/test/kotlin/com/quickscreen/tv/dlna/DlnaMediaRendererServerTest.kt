package com.quickscreen.tv.dlna

import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

class DlnaMediaRendererServerTest {

    private data class RawHttpResponse(
        val statusCode: Int,
        val headers: Map<String, String>,
        val body: String,
    )

    private fun sendRawHttp(
        port: Int,
        method: String,
        path: String,
        headers: Map<String, String> = emptyMap(),
        body: String = "",
    ): RawHttpResponse {
        val bodyBytes = body.toByteArray(StandardCharsets.UTF_8)
        Socket("127.0.0.1", port).use { sock ->
            sock.soTimeout = 5_000
            val req = buildString {
                append(method).append(' ').append(path).append(" HTTP/1.1\r\n")
                append("Host: 127.0.0.1:").append(port).append("\r\n")
                for ((k, v) in headers) {
                    append(k).append(": ").append(v).append("\r\n")
                }
                if (bodyBytes.isNotEmpty() || method == "POST") {
                    append("Content-Length: ").append(bodyBytes.size).append("\r\n")
                }
                append("Connection: close\r\n\r\n")
            }
            val out = sock.getOutputStream()
            out.write(req.toByteArray(StandardCharsets.ISO_8859_1))
            if (bodyBytes.isNotEmpty()) out.write(bodyBytes)
            out.flush()

            val input = BufferedInputStream(sock.getInputStream())
            val raw = ByteArrayOutputStream()
            val buf = ByteArray(4096)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                raw.write(buf, 0, n)
            }
            val full = raw.toString(StandardCharsets.UTF_8.name())
            val splitIdx = full.indexOf("\r\n\r\n")
            val headText = if (splitIdx >= 0) full.substring(0, splitIdx) else full
            val respBody = if (splitIdx >= 0) full.substring(splitIdx + 4) else ""
            val lines = headText.split("\r\n")
            val statusCode = lines.firstOrNull()?.split(" ")?.getOrNull(1)?.toIntOrNull() ?: 0
            val respHeaders = LinkedHashMap<String, String>()
            for (line in lines.drop(1)) {
                val colon = line.indexOf(':')
                if (colon > 0) {
                    respHeaders[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim()
                }
            }
            return RawHttpResponse(statusCode, respHeaders, respBody)
        }
    }

    private fun soapEnvelope(serviceType: String, action: String, innerXml: String): String = """<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:$action xmlns:u="$serviceType">
      $innerXml
    </u:$action>
  </s:Body>
</s:Envelope>"""

    @Test
    fun `serves device xml with DMR-1_50, handles GENA SUBSCRIBE, SOAP AVTransport lifecycle, and entity unescaping`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        var roomName = "QuickScreen TV & Hall"
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { roomName },
            deviceIdProvider = { "tv-device-42" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            assertTrue(port > 0)

            // 1. GET /dlna/device.xml
            val deviceResp = sendRawHttp(port, "GET", "/dlna/device.xml")
            assertEquals(200, deviceResp.statusCode)
            assertTrue(deviceResp.body.contains("urn:schemas-upnp-org:device:MediaRenderer:1"))
            assertTrue(deviceResp.body.contains(">DMR-1.50</dlna:X_DLNADOC>"))
            assertTrue(deviceResp.body.contains("<friendlyName>QuickScreen TV &amp; Hall</friendlyName>"))
            assertTrue(deviceResp.body.contains("<UDN>uuid:51756963-6b53-6372-6565-"))
            assertTrue(deviceResp.body.contains("urn:schemas-upnp-org:service:AVTransport:1"))
            assertTrue(deviceResp.body.contains("urn:schemas-upnp-org:service:RenderingControl:1"))
            assertTrue(deviceResp.body.contains("urn:schemas-upnp-org:service:ConnectionManager:1"))

            // Dynamic friendlyName reflects live rename
            roomName = "301 会议室"
            val renamedResp = sendRawHttp(port, "GET", "/dlna/device.xml")
            assertTrue(renamedResp.body.contains("<friendlyName>301 会议室</friendlyName>"))

            // 2. GENA SUBSCRIBE / UNSUBSCRIBE
            val subResp = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf("CALLBACK" to "<http://127.0.0.1:8080/notify>", "NT" to "upnp:event"),
            )
            assertEquals(200, subResp.statusCode)
            val sid = subResp.headers["sid"].orEmpty()
            assertTrue(sid.startsWith("uuid:"), "Expected uuid SID, got: $sid")
            assertEquals("Second-1800", subResp.headers["timeout"])

            val unsubResp = sendRawHttp(port, "UNSUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to sid))
            assertEquals(200, unsubResp.statusCode)

            // 3. SetAVTransportURI with XML entities (&amp;, &#38;, etc.)
            val encodedUrl = "https://cdn.iqiyi.com/play.m3u8?vid=123&amp;token=a&#38;tag=&quot;hd&quot;"
            val expectedUrl = "https://cdn.iqiyi.com/play.m3u8?vid=123&token=a&tag=\"hd\""
            val setUriResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to "iQIYI/14.0 iPhone",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$encodedUrl</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, setUriResp.statusCode)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals("dlna_video", coordinator.state.value.activeMode)
            assertEquals(expectedUrl, coordinator.state.value.activeMediaUrl)
            assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)
            val activeSessionId = coordinator.state.value.sessionId!!

            // 4. Seek + GetPositionInfo
            val commands = mutableListOf<DlnaRemoteCommand>()
            val collectorJob = launch {
                commands += server.remoteCommands.first()
            }
            // Give collector a moment to subscribe
            kotlinx.coroutines.delay(50)
            val seekResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Seek\"",
                    "User-Agent" to "iQIYI/14.0 iPhone",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "Seek",
                    "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>00:01:23.500</Target>",
                ),
            )
            assertEquals(200, seekResp.statusCode)
            withTimeout(2_000) { collectorJob.join() }
            assertEquals(listOf(DlnaRemoteCommand.Scrub(83_500L, sessionId = activeSessionId)), commands)

            server.reportPlaybackState(isPlaying = true, positionMs = 85_000L, durationMs = 3_600_000L)
            val posResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf("SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#GetPositionInfo\""),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "GetPositionInfo", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(200, posResp.statusCode)
            assertTrue(posResp.body.contains("<RelTime>00:01:25</RelTime>"))
            assertTrue(posResp.body.contains("<TrackDuration>01:00:00</TrackDuration>"))

            val infoResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf("SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#GetTransportInfo\""),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "GetTransportInfo", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(200, infoResp.statusCode)
            assertTrue(infoResp.body.contains("<CurrentTransportState>PLAYING</CurrentTransportState>"))

            // 5. ConnectionManager GetProtocolInfo
            val protoResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/connectionmanager",
                headers = mapOf("SOAPACTION" to "\"urn:schemas-upnp-org:service:ConnectionManager:1#GetProtocolInfo\""),
                body = soapEnvelope("urn:schemas-upnp-org:service:ConnectionManager:1", "GetProtocolInfo", ""),
            )
            assertEquals(200, protoResp.statusCode)
            assertTrue(protoResp.body.contains("application/vnd.apple.mpegurl"))
            assertTrue(protoResp.body.contains("audio/mpegurl"))
            assertTrue(protoResp.body.contains("audio/x-mpegurl"))
            assertTrue(protoResp.body.contains("video/x-flv"))
            assertTrue(protoResp.body.contains("video/flv"))
            assertTrue(protoResp.body.contains("video/mp2t"))
            assertTrue(protoResp.body.contains("application/dash+xml"))
            assertTrue(protoResp.body.contains("http-get:*:*:*"))

            // 6. Stop returns coordinator to IDLE
            val stopResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Stop\"",
                    "User-Agent" to "iQIYI/14.0 iPhone",
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Stop", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(200, stopResp.statusCode)
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `rejects SetAVTransportURI with SOAP Fault 701 when PIN is enabled`() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(
                    castPinEnabled = true,
                    castPinMode = "static",
                    castPinStatic = "4829",
                ),
            ),
            scope = scope,
        )
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-pin-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val resp = sendRawHttp(
                server.actualHttpPort,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf("SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\""),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>https://cdn.example/video.mp4</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(500, resp.statusCode)
            assertTrue(resp.body.contains("<errorCode>701</errorCode>"))
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `SetAVTransportURI with empty or null CurrentURI exits active DLNA session to IDLE`() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-clear-uri-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort

            val clientUa = "iQIYI/14.0 iPhone"
            val startResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "'urn:schemas-upnp-org:service:AVTransport:1#setavtransporturi'",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/video.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, startResp.statusCode)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            // Empty CurrentURI acts as clear/exit and returns 200 OK
            val clearResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI></CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, clearResp.statusCode)
            assertEquals(CastState.IDLE, coordinator.state.value.state)

            // Restart and test "null" CurrentURI
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to clientUa,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/video2.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            val nullResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>null</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, nullResp.statusCode)
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `Pause followed by AVTransport UNSUBSCRIBE exits to IDLE after grace period`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val nowMs = AtomicLong(10_000L)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-unsub-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
            pausedClientIdleTimeoutMs = 5_000L,
            unsubscribePauseGraceMs = 150L,
            clockMs = { nowMs.get() },
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort

            val clientUa = "iQIYI/14.0 iPhone"
            val subResp = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf(
                    "CALLBACK" to "<http://127.0.0.1:8080/notify>",
                    "NT" to "upnp:event",
                    "User-Agent" to clientUa,
                ),
            )
            val sid = subResp.headers["sid"].orEmpty()

            sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/ep1.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            val pauseResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(200, pauseResp.statusCode)
            sendRawHttp(port, "UNSUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to sid))

            // Still active before grace period elapses
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            nowMs.addAndGet(200L)
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    kotlinx.coroutines.delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `Pause with abandoned polling exits after idle timeout while active GetPositionInfo stays alive`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val nowMs = AtomicLong(20_000L)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-pause-idle-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
            pausedClientIdleTimeoutMs = 300L,
            unsubscribePauseGraceMs = 150L,
            clockMs = { nowMs.get() },
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort

            val clientUa = "iQIYI/14.0 iPhone"
            sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/ep2.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            val pauseResp = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                    "User-Agent" to clientUa,
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(200, pauseResp.statusCode)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            // Active GetPositionInfo polling keeps the paused session alive well beyond pausedClientIdleTimeoutMs
            repeat(3) {
                nowMs.addAndGet(200L)
                val pollResp = sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#GetPositionInfo\"",
                        "User-Agent" to clientUa,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "GetPositionInfo", "<InstanceID>0</InstanceID>"),
                )
                assertEquals(200, pollResp.statusCode)
                kotlinx.coroutines.delay(60L)
                assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            }

            // Once polling stops and idle timeout elapses, watchdog exits to IDLE
            nowMs.addAndGet(350L)
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    kotlinx.coroutines.delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `resolveDlnaControllerIdentity distinguishes LAN IP and loopback clients safely`() {
        assertNull(resolveDlnaControllerIdentity("", emptyMap()))
        assertNull(resolveDlnaControllerIdentity("127.0.0.1", emptyMap()))
        assertNull(resolveDlnaControllerIdentity("::1", emptyMap()))
        assertNull(resolveDlnaControllerIdentity("0:0:0:0:0:0:0:1", emptyMap()))
        assertEquals(
            "loopback|iQIYI/14.0",
            resolveDlnaControllerIdentity("127.0.0.1", mapOf("user-agent" to "  iQIYI/14.0  ")),
        )
        assertEquals(
            "loopback|iQIYI/14.0|av-client-1",
            resolveDlnaControllerIdentity(
                "::1",
                mapOf("user-agent" to "iQIYI/14.0", "x-av-client-info" to "av-client-1"),
            ),
        )
        assertNull(resolveDlnaControllerIdentity("192.168.1.42", emptyMap()))
        assertEquals(
            "192.168.1.42|iQIYI/14.0",
            resolveDlnaControllerIdentity("192.168.1.42", mapOf("user-agent" to "iQIYI/14.0")),
        )
        assertEquals(
            "192.168.1.42|iQIYI/14.0|dlna-client-7",
            resolveDlnaControllerIdentity(
                "192.168.1.42",
                mapOf("User-Agent" to "iQIYI/14.0", "X-DLNA-Client" to "dlna-client-7"),
            ),
        )
    }

    @Test
    fun `S2 first_locked allows owning DLNA controller to switch episode while rejecting B and anonymous loopback with 701`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = scope,
        )
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-s2-lock-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            val uaA = "iQIYI/14.0 iPhone"
            val uaB = "iPhone/17.0 DLNA"
            val ep1Url = "https://cdn.iqiyi.com/ep1.m3u8"
            val ep2Url = "https://cdn.iqiyi.com/ep2.m3u8"
            val intruderUrl = "https://example.invalid/intruder.mp4"

            // Controller A starts ep1 -> 200 OK
            val respA1 = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to uaA,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$ep1Url</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, respA1.statusCode)
            val sessionIdA = coordinator.state.value.sessionId!!
            assertEquals(ep1Url, coordinator.state.value.activeMediaUrl)
            assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)

            // Controller A switches to ep2 -> 200 OK, preserves same sessionId
            val respA2 = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to uaA,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$ep2Url</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, respA2.statusCode)
            assertEquals(sessionIdA, coordinator.state.value.sessionId)
            assertEquals(ep2Url, coordinator.state.value.activeMediaUrl)
            assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)

            // Controller B tries to replace URL under first_locked -> 500 SOAP Fault 701, A's URL preserved
            val respB = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to uaB,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$intruderUrl</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(500, respB.statusCode)
            assertTrue(respB.body.contains("<errorCode>701</errorCode>"))
            assertEquals(sessionIdA, coordinator.state.value.sessionId)
            assertEquals(ep2Url, coordinator.state.value.activeMediaUrl)
            assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)

            // Anonymous loopback client (no User-Agent / X-AV-Client-Info) is also rejected with 701
            val respAnon = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$intruderUrl</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(500, respAnon.statusCode)
            assertTrue(respAnon.body.contains("<errorCode>701</errorCode>"))
            assertEquals(sessionIdA, coordinator.state.value.sessionId)
            assertEquals(ep2Url, coordinator.state.value.activeMediaUrl)
            assertEquals("爱奇艺 App", coordinator.state.value.activeCaster)

            // Controller B also cannot clear URI or Stop A's session
            val respBClear = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to uaB,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI></CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(500, respBClear.statusCode)
            assertTrue(respBClear.body.contains("<errorCode>701</errorCode>"))
            assertEquals(sessionIdA, coordinator.state.value.sessionId)
            assertEquals(ep2Url, coordinator.state.value.activeMediaUrl)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `S3 DLNA Seek Play Pause Stop SetVolume SetMute during active AirPlay video return 701 and emit 0 commands`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-s3-isolation-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort

            // Active AirPlay HLS video session owns CASTING_AP_VIDEO (activeMode = "airplay_video")
            val airplayAdmission = coordinator.requestAirPlayVideo(
                deviceName = "Danny's iPhone",
                mediaUrl = "https://cdn.apple.example/movie.m3u8",
                startPositionSec = 12.0,
            )
            assertTrue(airplayAdmission is com.quickscreen.tv.coordinator.SessionAdmission.Admitted)
            val airplaySessionId = coordinator.state.value.sessionId!!

            val emittedCommands = mutableListOf<DlnaRemoteCommand>()
            val collectorJob = launch {
                server.remoteCommands.collect { emittedCommands += it }
            }
            delay(50)

            val ua = "iQIYI/14.0 iPhone"
            val avActions = listOf(
                "Seek" to "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>00:01:23</Target>",
                "Play" to "<InstanceID>0</InstanceID><Speed>1</Speed>",
                "Pause" to "<InstanceID>0</InstanceID>",
                "Stop" to "<InstanceID>0</InstanceID>",
                "SetAVTransportURI" to "<InstanceID>0</InstanceID><CurrentURI></CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
            )
            for ((action, innerXml) in avActions) {
                val resp = sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#$action\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", action, innerXml),
                )
                assertEquals(500, resp.statusCode, "Expected 500 SOAP Fault for DLNA $action during AirPlay video")
                assertTrue(resp.body.contains("<errorCode>701</errorCode>"), "Expected 701 for DLNA $action")
            }

            val rcActions = listOf(
                "SetVolume" to "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>25</DesiredVolume>",
                "SetMute" to "<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>1</DesiredMute>",
            )
            for ((action, innerXml) in rcActions) {
                val resp = sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/renderingcontrol",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:RenderingControl:1#$action\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:RenderingControl:1", action, innerXml),
                )
                assertEquals(500, resp.statusCode, "Expected 500 SOAP Fault for DLNA $action during AirPlay video")
                assertTrue(resp.body.contains("<errorCode>701</errorCode>"), "Expected 701 for DLNA $action")
            }

            delay(50)
            collectorJob.cancel()

            assertTrue(emittedCommands.isEmpty(), "Expected 0 DLNA commands emitted during AirPlay video, got: $emittedCommands")
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals("airplay_video", coordinator.state.value.activeMode)
            assertEquals(airplaySessionId, coordinator.state.value.sessionId)
            assertEquals("https://cdn.apple.example/movie.m3u8", coordinator.state.value.activeMediaUrl)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `A1 controller B SUBSCRIBE UNSUBSCRIBE and polling never interrupt paused owner A while owner A UNSUBSCRIBE exits cleanly`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = scope,
        )
        val nowMs = AtomicLong(100_000L)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-a1-owner-watchdog" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
            pausedClientIdleTimeoutMs = 1_000L,
            unsubscribePauseGraceMs = 150L,
            clockMs = { nowMs.get() },
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            val uaA = "iQIYI/15.0 iPhone"
            val uaB = "Bilibili/8.0 Android"

            // A starts playback and subscribes
            val subA = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf("User-Agent" to uaA),
            )
            assertEquals(200, subA.statusCode)
            val sidA = subA.headers["sid"].orEmpty()
            assertTrue(sidA.startsWith("uuid:"))

            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/a1.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            val sessionIdA = coordinator.state.value.sessionId!!

            // B subscribes while A is playing
            val subB = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf("User-Agent" to uaB),
            )
            assertEquals(200, subB.statusCode)
            val sidB = subB.headers["sid"].orEmpty()

            // A pauses
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
                ).statusCode,
            )

            // B unsubscribes using B's SID
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "UNSUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("SID" to sidB, "User-Agent" to uaB),
                ).statusCode,
            )

            // Advance well past unsubscribePauseGraceMs (150ms), still below pausedClientIdleTimeoutMs (1000ms)
            nowMs.addAndGet(400L)
            delay(150L)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(sessionIdA, coordinator.state.value.sessionId)

            // A can resume Play seamlessly
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>"),
                ).statusCode,
            )
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)

            // A pauses again, B polls GetPositionInfo — B's poll must NOT extend A's idle timer
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
                ).statusCode,
            )
            nowMs.addAndGet(600L)
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#GetPositionInfo\"",
                        "User-Agent" to uaB,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "GetPositionInfo", "<InstanceID>0</InstanceID>"),
                ).statusCode,
            )
            nowMs.addAndGet(500L) // total 1100ms since A's pause -> exceeds 1000ms idle timeout despite B's poll
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)

            // Restart A: stale sidA from ended Session 1 must NOT terminate Session 2,
            // while A's fresh subscription sidA2 for Session 2 triggers fast exit after unsubscribePauseGraceMs
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/a1-second.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )
            val sessionIdA2 = coordinator.state.value.sessionId!!
            assertTrue(sessionIdA2 != sessionIdA)

            val subA2 = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf("User-Agent" to uaA),
            )
            assertEquals(200, subA2.statusCode)
            val sidA2 = subA2.headers["sid"].orEmpty()

            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
                ).statusCode,
            )
            // Unsubscribing stale sidA from Session 1 must NOT exit Session 2
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "UNSUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("SID" to sidA),
                ).statusCode,
            )
            nowMs.addAndGet(300L)
            delay(150L)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(sessionIdA2, coordinator.state.value.sessionId)

            // Unsubscribing Session 2's own sidA2 triggers fast exit after unsubscribePauseGraceMs
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "UNSUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("SID" to sidA2),
                ).statusCode,
            )
            nowMs.addAndGet(200L)
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `A2 delayed Stop from controller A does not tear down preempting controller B under last_wins`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "last_wins"),
            ),
            scope = scope,
        )
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-a2-race-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            val uaA = "iQIYI/15.0 iPhone"
            val uaB = "TencentVideo/9.0 iPhone"
            val urlA = "https://cdn.iqiyi.com/movieA.m3u8"
            val urlB = "https://cdn.qq.com/movieB.m3u8"

            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to uaA,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>$urlA</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )
            val sessionA = coordinator.state.value.sessionId!!

            // Pause A's Stop right before stopOwnedDlnaSession acquires stateLock
            val enteredStopHook = CountDownLatch(1)
            val releaseStopHook = CountDownLatch(1)
            server.beforeStopLockHookForTest = { reason ->
                if (reason == "dlna_stop") {
                    enteredStopHook.countDown()
                    releaseStopHook.await(5, TimeUnit.SECONDS)
                }
            }

            val stopRespA = AtomicReference<RawHttpResponse?>()
            val threadA = Thread {
                stopRespA.set(
                    sendRawHttp(
                        port,
                        "POST",
                        "/dlna/control/avtransport",
                        headers = mapOf(
                            "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Stop\"",
                            "User-Agent" to uaA,
                        ),
                        body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Stop", "<InstanceID>0</InstanceID>"),
                    ),
                )
            }.apply { start() }

            assertTrue(enteredStopHook.await(3, TimeUnit.SECONDS), "Expected A's Stop to reach beforeStopLockHookForTest")

            // While A is suspended, Controller B preempts under last_wins
            val respB = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to uaB,
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$urlB</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
            )
            assertEquals(200, respB.statusCode)
            val sessionB = coordinator.state.value.sessionId!!
            assertTrue(sessionB != sessionA)
            assertEquals(urlB, coordinator.state.value.activeMediaUrl)

            // Release A's delayed Stop and wait for completion
            releaseStopHook.countDown()
            threadA.join(5_000)
            assertEquals(200, stopRespA.get()?.statusCode)

            // B's sessionId, activeMediaUrl, CASTING_AP_VIDEO state, and controller ownership remain completely intact!
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(sessionB, coordinator.state.value.sessionId)
            assertEquals(urlB, coordinator.state.value.activeMediaUrl)
            assertEquals("腾讯视频 App", coordinator.state.value.activeCaster)

            // B still owns playback control (Play returns 200) while A is rejected (701)
            val playB = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
                    "User-Agent" to uaB,
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>"),
            )
            assertEquals(200, playB.statusCode)

            val pauseA = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                    "User-Agent" to uaA,
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
            )
            assertEquals(500, pauseA.statusCode)
            assertTrue(pauseA.body.contains("<errorCode>701</errorCode>"))
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `A3 same LAN IP fingerprinted session rejects different app and headerless requests`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = scope,
        )
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-a3-lan-identity" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )
        try {
            val lanIp = "192.168.8.90"
            val ep1 = "https://cdn.iqiyi.com/ep1.m3u8"
            val ep2 = "https://cdn.iqiyi.com/ep2.m3u8"
            val hijack = "https://cdn.evil.invalid/hijack.mp4"

            // iQIYI/15.0 on 192.168.8.90 starts session -> 200 OK
            val startResp = server.dispatchHttpRequestForTest(
                method = "POST",
                path = "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to "iQIYI/15.0",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$ep1</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
                remoteIp = lanIp,
            )
            assertTrue(startResp.startsWith("HTTP/1.1 200 OK"))
            val sessionA = coordinator.state.value.sessionId!!
            assertEquals(ep1, coordinator.state.value.activeMediaUrl)

            // Different app (Bilibili/8.0) on the SAME LAN IP 192.168.8.90 -> rejected with 701
            val diffAppSetUri = server.dispatchHttpRequestForTest(
                method = "POST",
                path = "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to "Bilibili/8.0",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$hijack</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
                remoteIp = lanIp,
            )
            assertTrue(diffAppSetUri.startsWith("HTTP/1.1 500"))
            assertTrue(diffAppSetUri.contains("<errorCode>701</errorCode>"))
            assertEquals(ep1, coordinator.state.value.activeMediaUrl)

            // Headerless request (User-Agent omitted) on the SAME LAN IP 192.168.8.90 -> rejected with 701 (no ip| fallback!)
            val headerlessSetUri = server.dispatchHttpRequestForTest(
                method = "POST",
                path = "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$hijack</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
                remoteIp = lanIp,
            )
            assertTrue(headerlessSetUri.startsWith("HTTP/1.1 500"))
            assertTrue(headerlessSetUri.contains("<errorCode>701</errorCode>"))
            assertEquals(ep1, coordinator.state.value.activeMediaUrl)

            val headerlessStop = server.dispatchHttpRequestForTest(
                method = "POST",
                path = "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Stop\"",
                ),
                body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Stop", "<InstanceID>0</InstanceID>"),
                remoteIp = lanIp,
            )
            assertTrue(headerlessStop.startsWith("HTTP/1.1 500"))
            assertTrue(headerlessStop.contains("<errorCode>701</errorCode>"))
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(sessionA, coordinator.state.value.sessionId)

            // Same LAN IP + same fingerprint (iQIYI/15.0) succeeds for same-session episode switch
            val sameAppSwitch = server.dispatchHttpRequestForTest(
                method = "POST",
                path = "/dlna/control/avtransport",
                headers = mapOf(
                    "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                    "User-Agent" to "iQIYI/15.0",
                ),
                body = soapEnvelope(
                    "urn:schemas-upnp-org:service:AVTransport:1",
                    "SetAVTransportURI",
                    "<InstanceID>0</InstanceID><CurrentURI>$ep2</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                ),
                remoteIp = lanIp,
            )
            assertTrue(sameAppSwitch.startsWith("HTTP/1.1 200 OK"))
            assertEquals(sessionA, coordinator.state.value.sessionId)
            assertEquals(ep2, coordinator.state.value.activeMediaUrl)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `A5 GENA lifecycle pushes initial and state-change NOTIFY events enforces 412 on invalid or expired SID and stops after UNSUBSCRIBE`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val nowMs = AtomicLong(50_000L)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-a5-gena-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
            clockMs = { nowMs.get() },
        )

        data class CapturedNotify(val requestLine: String, val headers: Map<String, String>, val body: String)
        val receivedNotifies = CopyOnWriteArrayList<CapturedNotify>()
        val callbackServer = ServerSocket(0)
        val callbackPort = callbackServer.localPort
        val callbackAcceptThread = Thread {
            while (!callbackServer.isClosed) {
                val client = runCatching { callbackServer.accept() }.getOrNull() ?: break
                client.use { sock ->
                    runCatching {
                        sock.soTimeout = 2_000
                        val input = BufferedInputStream(sock.getInputStream())
                        val headerBuf = ByteArrayOutputStream()
                        var st = 0
                        while (true) {
                            val b = input.read()
                            if (b == -1) break
                            headerBuf.write(b)
                            st = when {
                                st == 0 && b == '\r'.code -> 1
                                st == 1 && b == '\n'.code -> 2
                                st == 2 && b == '\r'.code -> 3
                                st == 3 && b == '\n'.code -> 4
                                b == '\r'.code -> 1
                                else -> 0
                            }
                            if (st == 4) break
                        }
                        val headStr = headerBuf.toString(StandardCharsets.ISO_8859_1.name())
                        val lines = headStr.split("\r\n")
                        val reqLine = lines.firstOrNull().orEmpty()
                        val hdrs = LinkedHashMap<String, String>()
                        for (line in lines.drop(1)) {
                            val idx = line.indexOf(':')
                            if (idx > 0) hdrs[line.substring(0, idx).trim().lowercase()] = line.substring(idx + 1).trim()
                        }
                        val len = hdrs["content-length"]?.toIntOrNull() ?: 0
                        val bodyBytes = ByteArray(len)
                        var off = 0
                        while (off < len) {
                            val n = input.read(bodyBytes, off, len - off)
                            if (n <= 0) break
                            off += n
                        }
                        receivedNotifies += CapturedNotify(reqLine, hdrs, String(bodyBytes, 0, off, StandardCharsets.UTF_8))
                        val ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        sock.getOutputStream().write(ok.toByteArray(StandardCharsets.ISO_8859_1))
                        sock.getOutputStream().flush()
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            val ua = "iQIYI/15.0 iPhone"

            // Malformed CALLBACK -> 412; invalid NT -> 412; unknown SID renewal/unsub -> 412
            assertEquals(
                412,
                sendRawHttp(
                    port,
                    "SUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("CALLBACK" to "<ftp://bad.host/cb>", "NT" to "upnp:event"),
                ).statusCode,
            )
            assertEquals(
                412,
                sendRawHttp(
                    port,
                    "SUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("CALLBACK" to "<http://127.0.0.1:$callbackPort/cb>", "NT" to "wrong:nt"),
                ).statusCode,
            )
            assertEquals(
                412,
                sendRawHttp(port, "SUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to "uuid:unknown")).statusCode,
            )
            assertEquals(
                412,
                sendRawHttp(port, "UNSUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to "uuid:unknown")).statusCode,
            )

            // Valid SUBSCRIBE with CALLBACK + NT + custom TIMEOUT (clamped to 60..7200)
            val subResp = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf(
                    "CALLBACK" to "<http://127.0.0.1:$callbackPort/dlna-cb>",
                    "NT" to "upnp:event",
                    "TIMEOUT" to "Second-120",
                    "User-Agent" to ua,
                ),
            )
            assertEquals(200, subResp.statusCode)
            val sid = subResp.headers["sid"].orEmpty()
            assertTrue(sid.startsWith("uuid:"))
            assertEquals("Second-120", subResp.headers["timeout"])

            // Conflicting SID + CALLBACK -> 400 Bad Request
            assertEquals(
                400,
                sendRawHttp(
                    port,
                    "SUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("SID" to sid, "CALLBACK" to "<http://127.0.0.1:$callbackPort/dlna-cb>"),
                ).statusCode,
            )

            // Wait for initial SEQ: 0 NOTIFY
            withTimeout(3_000) {
                while (receivedNotifies.size < 1) delay(20L)
            }
            assertTrue(receivedNotifies[0].requestLine.startsWith("NOTIFY /dlna-cb HTTP/1.1"))
            assertEquals("upnp:event", receivedNotifies[0].headers["nt"])
            assertEquals("upnp:propchange", receivedNotifies[0].headers["nts"])
            assertEquals(sid, receivedNotifies[0].headers["sid"])
            assertEquals("0", receivedNotifies[0].headers["seq"])
            assertTrue(receivedNotifies[0].body.contains("e:propertyset"))
            assertTrue(receivedNotifies[0].body.contains("STOPPED"))

            // SetAVTransportURI -> SEQ: 1 (TRANSITIONING)
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>https://cdn.iqiyi.com/gena.m3u8</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )
            withTimeout(3_000) {
                while (receivedNotifies.size < 2) delay(20L)
            }
            assertEquals("1", receivedNotifies[1].headers["seq"])
            assertTrue(receivedNotifies[1].body.contains("TRANSITIONING"))

            // Play -> SEQ: 2 (PLAYING)
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>"),
                ).statusCode,
            )
            withTimeout(3_000) {
                while (receivedNotifies.size < 3) delay(20L)
            }
            assertEquals("2", receivedNotifies[2].headers["seq"])
            assertTrue(receivedNotifies[2].body.contains("PLAYING"))

            // Pause -> SEQ: 3 (PAUSED_PLAYBACK)
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Pause\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Pause", "<InstanceID>0</InstanceID>"),
                ).statusCode,
            )
            withTimeout(3_000) {
                while (receivedNotifies.size < 4) delay(20L)
            }
            assertEquals("3", receivedNotifies[3].headers["seq"])
            assertTrue(receivedNotifies[3].body.contains("PAUSED_PLAYBACK"))

            // Renewal extends timeout
            nowMs.addAndGet(100_000L) // still before initial 120s expiry
            val renewResp = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf("SID" to sid, "TIMEOUT" to "Second-300"),
            )
            assertEquals(200, renewResp.statusCode)
            assertEquals(sid, renewResp.headers["sid"])
            assertEquals("Second-300", renewResp.headers["timeout"])

            // UNSUBSCRIBE succeeds and stops further NOTIFY pushes
            assertEquals(
                200,
                sendRawHttp(port, "UNSUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to sid)).statusCode,
            )
            // Second UNSUBSCRIBE on removed SID returns 412
            assertEquals(
                412,
                sendRawHttp(port, "UNSUBSCRIBE", "/dlna/event/avtransport", headers = mapOf("SID" to sid)).statusCode,
            )

            val countBeforePlay = receivedNotifies.size
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
                        "User-Agent" to ua,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>"),
                ).statusCode,
            )
            delay(150L)
            assertEquals(countBeforePlay, receivedNotifies.size)

            // Expired SID returns 412 on renewal
            val shortSub = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/renderingcontrol",
                headers = mapOf(
                    "CALLBACK" to "<http://127.0.0.1:$callbackPort/rc-cb>",
                    "NT" to "upnp:event",
                    "TIMEOUT" to "Second-60",
                    "User-Agent" to ua,
                ),
            )
            assertEquals(200, shortSub.statusCode)
            val rcSid = shortSub.headers["sid"].orEmpty()
            withTimeout(3_000) {
                while (receivedNotifies.none { it.headers["sid"] == rcSid }) delay(20L)
            }
            nowMs.addAndGet(65_000L)
            assertEquals(
                412,
                sendRawHttp(port, "SUBSCRIBE", "/dlna/event/renderingcontrol", headers = mapOf("SID" to rcSid)).statusCode,
            )
        } finally {
            runCatching { callbackServer.close() }
            callbackAcceptThread.interrupt()
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `S2 stale Session 1 UNSUBSCRIBE and renewal from same phone never arm or alter Session 2 timer while pre-play sub binds to next session`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(
            initialConfig = QuickScreenConfig(
                security = SecurityConfig(preemptionPolicy = "first_locked"),
            ),
            scope = scope,
        )
        val nowMs = AtomicLong(200_000L)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-s2-stale-session-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
            pausedClientIdleTimeoutMs = 2_000L,
            unsubscribePauseGraceMs = 150L,
            clockMs = { nowMs.get() },
        )
        try {
            assertTrue(server.start())
            val port = server.actualHttpPort
            val service = "urn:schemas-upnp-org:service:AVTransport:1"
            val ua = "iQIYI"
            val route = "/dlna/event/avtransport"

            fun sendAv(action: String, innerXml: String = "") = sendRawHttp(
                port,
                "POST",
                "/dlna/control/avtransport",
                headers = mapOf("SOAPACTION" to "$service#$action", "User-Agent" to ua),
                body = soapEnvelope(service, action, "<InstanceID>0</InstanceID>$innerXml"),
            )

            // Exact S2 repro from ReviewPlaybackTest.staleSession():
            // 1. Session 1 starts and phone subscribes -> sid1 bound strictly to Session 1
            assertEquals(200, sendAv("SetAVTransportURI", "<CurrentURI>https://cdn.example/s1.mp4</CurrentURI>").statusCode)
            val session1 = coordinator.state.value.sessionId!!
            val sub1 = sendRawHttp(port, "SUBSCRIBE", route, headers = mapOf("User-Agent" to ua))
            assertEquals(200, sub1.statusCode)
            val sid1 = sub1.headers["sid"]!!

            // 2. Session 1 stops; same phone starts Session 2 + Play + Pause (no new sub yet)
            assertEquals(200, sendAv("Stop").statusCode)
            assertEquals(CastState.IDLE, coordinator.state.value.state)

            assertEquals(200, sendAv("SetAVTransportURI", "<CurrentURI>https://cdn.example/s2.mp4</CurrentURI>").statusCode)
            val session2 = coordinator.state.value.sessionId!!
            assertTrue(session1 != session2)
            assertEquals(200, sendAv("Play", "<Speed>1</Speed>").statusCode)
            assertEquals(200, sendAv("Pause").statusCode)

            // 3. Stale renewal on sid1 must NOT extend Session 2's paused idle timer
            nowMs.addAndGet(400L)
            assertEquals(
                200,
                sendRawHttp(port, "SUBSCRIBE", route, headers = mapOf("User-Agent" to ua, "SID" to sid1)).statusCode,
            )

            // 4. Late UNSUBSCRIBE on Session 1's sid1 returns 200 but MUST NOT arm Session 2's disconnect timer
            val unsubOld = sendRawHttp(port, "UNSUBSCRIBE", route, headers = mapOf("User-Agent" to ua, "SID" to sid1))
            assertEquals(200, unsubOld.statusCode)

            // Advance well past unsubscribePauseGraceMs (150ms), still below pausedClientIdleTimeoutMs (2000ms)
            nowMs.addAndGet(500L)
            delay(150L)
            assertEquals(CastState.CASTING_AP_VIDEO, coordinator.state.value.state)
            assertEquals(session2, coordinator.state.value.sessionId)

            // Total elapsed since Pause = 400 + 500 = 900ms; advance 1200ms -> 2100ms (> 2000ms idle timeout)
            // Confirms stale sid1 renewal at +400ms did NOT reset Session 2's lastOwnerActivityAtMs
            nowMs.addAndGet(1_200L)
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)

            // 5. Pre-play subscription (boundSessionId == null while idle) binds to next Session 3 from same phone
            val prePlaySub = sendRawHttp(port, "SUBSCRIBE", route, headers = mapOf("User-Agent" to ua))
            assertEquals(200, prePlaySub.statusCode)
            val prePlaySid = prePlaySub.headers["sid"]!!

            assertEquals(200, sendAv("SetAVTransportURI", "<CurrentURI>https://cdn.example/s3.mp4</CurrentURI>").statusCode)
            val session3 = coordinator.state.value.sessionId!!
            assertTrue(session3 != session2)
            assertEquals(200, sendAv("Pause").statusCode)

            // Unsubscribing prePlaySid now owns Session 3 and triggers fast exit after unsubscribePauseGraceMs
            assertEquals(
                200,
                sendRawHttp(port, "UNSUBSCRIBE", route, headers = mapOf("User-Agent" to ua, "SID" to prePlaySid)).statusCode,
            )
            nowMs.addAndGet(200L)
            withTimeout(2_000) {
                while (coordinator.state.value.state != CastState.IDLE) {
                    delay(20L)
                }
            }
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        } finally {
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun `S3 validateSafeGenaCallbackUrls enforces literal LAN or loopback IP matching subscriber without DNS`() {
        // Valid matching loopback & private LAN literals
        assertEquals(
            1,
            validateSafeGenaCallbackUrls("<http://127.0.0.1:8080/cb>", "127.0.0.1")?.size,
        )
        assertEquals(
            1,
            validateSafeGenaCallbackUrls("<http://[::1]:8080/cb>", "::1")?.size,
        )
        assertEquals(
            1,
            validateSafeGenaCallbackUrls("<http://192.168.8.10:9000/notify>", "192.168.8.10")?.size,
        )
        assertEquals(
            1,
            validateSafeGenaCallbackUrls("<http://192.168.8.10/notify>", "::ffff:192.168.8.10")?.size,
        )
        assertEquals(
            1,
            validateSafeGenaCallbackUrls("<http://[fe80::1]:8080/cb>", "fe80::1%wlan0")?.size,
        )

        // Rejected: WAN IP, DNS hostname, localhost hostname, mismatched LAN IP, invalid ports, scheme, userinfo, mixed list
        assertNull(validateSafeGenaCallbackUrls("<http://1.2.3.4:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://1.2.3.4:8080/cb>", "1.2.3.4"))
        assertNull(validateSafeGenaCallbackUrls("<http://example.com:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://localhost:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://192.168.8.99:8080/cb>", "192.168.8.10"))
        assertNull(validateSafeGenaCallbackUrls("<http://127.0.0.1:0/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://127.0.0.1:70000/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<https://127.0.0.1:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://user@127.0.0.1:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://0177.0.0.1:8080/cb>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("<http://0.0.0.0:8080/cb>", "0.0.0.0"))
        assertNull(validateSafeGenaCallbackUrls("<http://127.0.0.1:8080/ok> <http://1.2.3.4:8080/bad>", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("http://127.0.0.1:8080/no-brackets", "127.0.0.1"))
        assertNull(validateSafeGenaCallbackUrls("", "127.0.0.1"))
    }

    @Test
    fun `S3 SUBSCRIBE rejects WAN DNS and mismatched LAN CALLBACK with 412 and redacts signed URI for non-owning GENA subscribers`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val coordinator = CastSessionCoordinator(QuickScreenConfig(), scope)
        val server = DlnaMediaRendererServer(
            coordinator = coordinator,
            broadcastNameProvider = { "QuickScreen TV" },
            deviceIdProvider = { "tv-s3-ssrf-redaction-test" },
            lanIpProvider = { "192.168.8.56" },
            preferredHttpPort = 0,
            enableSsdp = false,
        )

        data class CapturedNotify(val path: String, val sid: String, val seq: String, val body: String)
        val receivedNotifies = CopyOnWriteArrayList<CapturedNotify>()
        val callbackServer = ServerSocket(0)
        val callbackPort = callbackServer.localPort
        val callbackAcceptThread = Thread {
            while (!callbackServer.isClosed) {
                val client = runCatching { callbackServer.accept() }.getOrNull() ?: break
                client.use { sock ->
                    runCatching {
                        sock.soTimeout = 2_000
                        val input = BufferedInputStream(sock.getInputStream())
                        val headerBuf = ByteArrayOutputStream()
                        var st = 0
                        while (true) {
                            val b = input.read()
                            if (b == -1) break
                            headerBuf.write(b)
                            st = when {
                                st == 0 && b == '\r'.code -> 1
                                st == 1 && b == '\n'.code -> 2
                                st == 2 && b == '\r'.code -> 3
                                st == 3 && b == '\n'.code -> 4
                                b == '\r'.code -> 1
                                else -> 0
                            }
                            if (st == 4) break
                        }
                        val headStr = headerBuf.toString(StandardCharsets.ISO_8859_1.name())
                        val lines = headStr.split("\r\n")
                        val reqLine = lines.firstOrNull().orEmpty()
                        val reqPath = reqLine.split(" ").getOrNull(1).orEmpty()
                        val hdrs = LinkedHashMap<String, String>()
                        for (line in lines.drop(1)) {
                            val idx = line.indexOf(':')
                            if (idx > 0) hdrs[line.substring(0, idx).trim().lowercase()] = line.substring(idx + 1).trim()
                        }
                        val len = hdrs["content-length"]?.toIntOrNull() ?: 0
                        val bodyBytes = ByteArray(len)
                        var off = 0
                        while (off < len) {
                            val n = input.read(bodyBytes, off, len - off)
                            if (n <= 0) break
                            off += n
                        }
                        receivedNotifies += CapturedNotify(
                            path = reqPath,
                            sid = hdrs["sid"].orEmpty(),
                            seq = hdrs["seq"].orEmpty(),
                            body = String(bodyBytes, 0, off, StandardCharsets.UTF_8),
                        )
                        val ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        sock.getOutputStream().write(ok.toByteArray(StandardCharsets.ISO_8859_1))
                        sock.getOutputStream().flush()
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            // Mismatched LAN IP via direct dispatch -> 412; matching LAN IP -> 200 (run before server.start() so no live socket attempt to synthetic LAN IP)
            val lanMismatch = server.dispatchHttpRequestForTest(
                method = "SUBSCRIBE",
                path = "/dlna/event/avtransport",
                headers = mapOf("CALLBACK" to "<http://192.168.8.99:8080/cb>", "NT" to "upnp:event"),
                remoteIp = "192.168.8.10",
            )
            assertTrue(lanMismatch.startsWith("HTTP/1.1 412"))

            val lanMatch = server.dispatchHttpRequestForTest(
                method = "SUBSCRIBE",
                path = "/dlna/event/avtransport",
                headers = mapOf("CALLBACK" to "<http://192.168.8.10:8080/cb>", "NT" to "upnp:event"),
                remoteIp = "192.168.8.10",
            )
            assertTrue(lanMatch.startsWith("HTTP/1.1 200 OK"))
            val lanSid = lanMatch.lineSequence()
                .firstOrNull { it.startsWith("SID:", ignoreCase = true) }
                ?.substringAfter(':')
                ?.trim()
                .orEmpty()
            assertTrue(lanSid.startsWith("uuid:"))
            val lanUnsub = server.dispatchHttpRequestForTest(
                method = "UNSUBSCRIBE",
                path = "/dlna/event/avtransport",
                headers = mapOf("SID" to lanSid),
                remoteIp = "192.168.8.10",
            )
            assertTrue(lanUnsub.startsWith("HTTP/1.1 200 OK"))

            assertTrue(server.start())
            val port = server.actualHttpPort

            // 1. SSRF / unsafe CALLBACK headers MUST be rejected with 412 Precondition Failed
            val invalidCallbacks = listOf(
                "<http://1.2.3.4:8080/cb>",
                "<http://example.com:8080/cb>",
                "<http://localhost:$callbackPort/cb>",
                "<http://192.168.8.99:8080/cb>",
                "<http://127.0.0.1:$callbackPort/ok> <http://1.2.3.4:8080/ssrf>",
            )
            for (cb in invalidCallbacks) {
                val resp = sendRawHttp(
                    port,
                    "SUBSCRIBE",
                    "/dlna/event/avtransport",
                    headers = mapOf("CALLBACK" to cb, "NT" to "upnp:event", "User-Agent" to "Attacker/1.0"),
                )
                assertEquals(412, resp.statusCode, "Expected 412 for unsafe CALLBACK=$cb")
            }

            // 2. Owner starts casting a signed URL with secret query token
            val signedSecret = "sig_secret_token_987654"
            val signedUrl = "https://cdn.iqiyi.com/private/movie.m3u8?token=$signedSecret&amp;exp=1999999999"
            val ownerUa = "iQIYI/15.0 iPhone"
            val nonOwnerUa = "Bilibili/8.0 Android"
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"",
                        "User-Agent" to ownerUa,
                    ),
                    body = soapEnvelope(
                        "urn:schemas-upnp-org:service:AVTransport:1",
                        "SetAVTransportURI",
                        "<InstanceID>0</InstanceID><CurrentURI>$signedUrl</CurrentURI><CurrentURIMetaData></CurrentURIMetaData>",
                    ),
                ).statusCode,
            )

            // Owner subscribes -> initial SEQ 0 NOTIFY MUST include signed URI
            val ownerSub = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf(
                    "CALLBACK" to "<http://127.0.0.1:$callbackPort/owner-cb>",
                    "NT" to "upnp:event",
                    "User-Agent" to ownerUa,
                ),
            )
            assertEquals(200, ownerSub.statusCode)
            val ownerSid = ownerSub.headers["sid"]!!

            // Non-owner subscribes -> initial SEQ 0 NOTIFY MUST redact CurrentTrackURI & AVTransportURI
            val otherSub = sendRawHttp(
                port,
                "SUBSCRIBE",
                "/dlna/event/avtransport",
                headers = mapOf(
                    "CALLBACK" to "<http://127.0.0.1:$callbackPort/other-cb>",
                    "NT" to "upnp:event",
                    "User-Agent" to nonOwnerUa,
                ),
            )
            assertEquals(200, otherSub.statusCode)
            val otherSid = otherSub.headers["sid"]!!

            withTimeout(3_000) {
                while (receivedNotifies.count { it.sid == ownerSid } < 1 || receivedNotifies.count { it.sid == otherSid } < 1) {
                    delay(20L)
                }
            }

            // Trigger state-change NOTIFY (Play) to both subscribers
            assertEquals(
                200,
                sendRawHttp(
                    port,
                    "POST",
                    "/dlna/control/avtransport",
                    headers = mapOf(
                        "SOAPACTION" to "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"",
                        "User-Agent" to ownerUa,
                    ),
                    body = soapEnvelope("urn:schemas-upnp-org:service:AVTransport:1", "Play", "<InstanceID>0</InstanceID><Speed>1</Speed>"),
                ).statusCode,
            )

            withTimeout(3_000) {
                while (receivedNotifies.count { it.sid == ownerSid } < 2 || receivedNotifies.count { it.sid == otherSid } < 2) {
                    delay(20L)
                }
            }

            val ownerNotifies = receivedNotifies.filter { it.sid == ownerSid }
            val otherNotifies = receivedNotifies.filter { it.sid == otherSid }
            assertEquals(2, ownerNotifies.size)
            assertEquals(2, otherNotifies.size)

            // Owning subscriber receives the full signed URI in both initial and state-change events
            for (n in ownerNotifies) {
                assertTrue(n.body.contains(signedSecret), "Owner NOTIFY seq=${n.seq} should contain URI")
                assertTrue(n.body.contains("movie.m3u8"))
            }

            // Non-owning subscriber receives redacted empty URIs and NEVER sees the signed token
            for (n in otherNotifies) {
                assertFalse(n.body.contains(signedSecret), "Non-owner NOTIFY seq=${n.seq} must not leak signed token")
                assertFalse(n.body.contains("movie.m3u8"), "Non-owner NOTIFY seq=${n.seq} must not leak media path")
                assertTrue(n.body.contains("CurrentTrackURI val=&quot;&quot;"), "Expected redacted CurrentTrackURI in ${n.body}")
                assertTrue(n.body.contains("AVTransportURI val=&quot;&quot;"), "Expected redacted AVTransportURI in ${n.body}")
            }
            assertTrue(otherNotifies.last().body.contains("PLAYING"))
        } finally {
            runCatching { callbackServer.close() }
            callbackAcceptThread.interrupt()
            server.stop()
            scope.cancel()
        }
    }
}
