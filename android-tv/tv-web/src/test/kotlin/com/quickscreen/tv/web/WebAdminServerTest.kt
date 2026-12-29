package com.quickscreen.tv.web

import com.quickscreen.tv.backup.ApkUpdateValidator
import com.quickscreen.tv.config.QuickScreenConfigRepository
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.coordinator.IncomingQsdSession
import com.quickscreen.tv.coordinator.MdnsAdvertiser
import com.quickscreen.tv.security.ManagedPairingRegistry
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.client.request.delete
import io.ktor.client.request.forms.MultiPartFormDataContent
import io.ktor.client.request.forms.formData
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.patch
import io.ktor.client.request.post
import io.ktor.client.request.put
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsBytes
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.websocket.Frame
import io.ktor.websocket.readText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.util.Locale
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class WebAdminServerTest {
    @Test
    fun `HEIC upload stores one item protects originals and cleans up companions`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { url, _, _, _, client, _ ->
            val jpg = byteArrayOf(-1, -40, -1, -32, 1, 2)
            val heic = byteArrayOf(0, 0, 0, 20) + "ftypheic0000heic".toByteArray()
            suspend fun upload(ratio: String, gain: Boolean, original: ByteArray = heic) =
                client.post("$url/api/v1/media/wallpapers?heicHeadroom=$ratio") {
                    setBody(MultiPartFormDataContent(formData {
                        fun part(name: String, data: ByteArray) = append(name, data, Headers.build {
                            append(HttpHeaders.ContentDisposition, "filename=\"$name\"")
                            append(HttpHeaders.ContentType, "application/octet-stream")
                        })
                        part("original", original)
                        part("base", jpg)
                        if (gain) part("gain", jpg)
                    }))
                }
            assertEquals(HttpStatusCode.BadRequest, upload("NaN", true).status)
            assertEquals(HttpStatusCode.BadRequest, upload("4", false).status)
            assertEquals(HttpStatusCode.BadRequest, upload("4", true, jpg).status)
            assertEquals(HttpStatusCode.BadRequest, upload("1", true).status)
            for (ratio in listOf("3.5", "1")) {
                val hdr = ratio != "1"
                val res = upload(ratio, hdr)
                assertEquals(HttpStatusCode.OK, res.status)
                val item = json.parseToJsonElement(res.bodyAsText()).jsonObject["config"]!!.jsonObject[
                    "wallpapers"]!!.jsonObject["items"]!!.jsonArray.last().jsonObject
                val id = item["id"]!!.jsonPrimitive.content
                val file = item["file"]!!.jsonPrimitive.content
                val media = tempDir.resolve("media")
                assertTrue(Files.readAllBytes(media.resolve("$id.heic")).contentEquals(heic))
                assertEquals(hdr, Files.exists(media.resolve("$id.gain")))
                assertEquals(HttpStatusCode.NotFound, client.get("$url/media/$id.heic").status)
                assertEquals(HttpStatusCode.NotFound, client.get("$url/media/$id.gain").status)
                assertTrue(client.get("$url/$file").bodyAsBytes().contentEquals(jpg))
                assertEquals(HttpStatusCode.OK, client.delete("$url/api/v1/media/wallpapers/$id").status)
                assertFalse(Files.exists(media.resolve("$id.heic")))
                assertFalse(Files.exists(media.resolve("$id.gain")))
                assertFalse(Files.exists(tempDir.resolve(file)))
            }
        }
    }


    private val json = Json { ignoreUnknownKeys = true }

    private fun withRunningServer(
        tempDir: Path,
        updateChecker: UpdateChecker = UpdateChecker {
            UpdateCheckResponse(
                currentVersion = "1.0.0",
                latestVersion = "1.1.0",
                updateAvailable = true,
                offline = false,
                releaseUrl = "https://github.com/example/quickscreen/releases/tag/v1.1.0",
            )
        },
        onApkInstalled: (Path) -> Unit = {},
        maxWallpaperWidthProvider: () -> Int = { 3840 },
        maxWallpaperHeightProvider: () -> Int = { 2160 },
        previewIdleTimeoutMs: Long = 10_000L,
        pairingRegistry: ManagedPairingRegistry = ManagedPairingRegistry(),
        apkUpdateValidator: ApkUpdateValidator = ApkUpdateValidator(),
        configRepository: QuickScreenConfigRepository? = null,
        diagnosticsAvailable: () -> Boolean? = { null },
        discoveryStatus: () -> DiscoveryStatus = { DiscoveryStatus() },
        block: suspend (baseUrl: String, wsUrl: String, server: WebAdminServer, coordinator: CastSessionCoordinator, client: HttpClient, mdnsNames: MutableList<String>) -> Unit,
    ) = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val mdnsNames = mutableListOf<String>()
        val repo = configRepository ?: QuickScreenConfigRepository(tempDir.resolve("config.json")).also { it.loadOrCreate() }
        val coordinator = CastSessionCoordinator(
            initialConfig = repo.current,
            scope = scope,
            mdnsAdvertiser = object : MdnsAdvertiser {
                override fun publish(broadcastName: String, txtRecords: Map<String, String>) {
                    mdnsNames += broadcastName
                }
            },
        )
        val server = WebAdminServer(
            configRepository = repo,
            diagnosticsAvailable = diagnosticsAvailable,
            discoveryStatus = discoveryStatus,
            coordinator = coordinator,
            mediaDir = tempDir.resolve("media"),
            updatesDir = tempDir.resolve("updates"),
            lanIpProvider = { "192.168.1.88" },
            appVersion = "1.0.0",
            maxWallpaperWidthProvider = maxWallpaperWidthProvider,
            maxWallpaperHeightProvider = maxWallpaperHeightProvider,
            previewIdleTimeoutMs = previewIdleTimeoutMs,
            pairingRegistry = pairingRegistry,
            apkUpdateValidator = apkUpdateValidator,
            updateChecker = updateChecker,
            apkInstallTrigger = onApkInstalled,
            host = "127.0.0.1",
            port = 0,
        )
        server.start()
        val client = HttpClient(CIO) {
            install(WebSockets)
        }
        try {
            val baseUrl = "http://127.0.0.1:${server.actualPort}"
            val wsUrl = "ws://127.0.0.1:${server.actualPort}/ws/v1/events"
            block(baseUrl, wsUrl, server, coordinator, client, mdnsNames)
        } finally {
            client.close()
            server.stop()
            scope.cancel()
        }
    }

    @Test
    fun diagnosticAuthorizationChecksExistingAdminOrLocalTrust() {
        val initial = SecurityConfig()
        assertFalse(mayEnableDiagnostics(initial, "192.168.1.10"))
        assertFalse(mayEnableDiagnostics(initial, ""))
        assertTrue(mayEnableDiagnostics(initial, "127.0.0.1"))
        assertTrue(mayEnableDiagnostics(initial.copy(adminPasswordHash = "configured"), "192.168.1.10"))
        assertTrue(mayEnableDiagnostics(initial.copy(managedPairingRequired = true), "192.168.1.10"))
    }

    @Test
    fun discoveryProbeAdvertisedOnlyForIdleReadyReceiver(@TempDir tempDir: Path) {
        var status = DiscoveryStatus()
        withRunningServer(tempDir, discoveryStatus = { status }) { base, _, _, coordinator, client, _ ->
            suspend fun allowed(): Boolean {
                val data = json.parseToJsonElement(client.get("$base/api/v1/bootstrap").bodyAsText()).jsonObject
                assertFalse(data.containsKey("last_peer_seconds"))
                return data.getValue("discovery_probe").jsonPrimitive.boolean
            }
            assertFalse(allowed())
            status = DiscoveryStatus(backend = "local", registered = listOf("AIRPLAY"))
            assertTrue(allowed())
            status = status.copy(busy = true)
            assertFalse(allowed())
            coordinator.requestAirPlayMirror("private-test-sender")
            status = status.copy(busy = false)
            assertFalse(allowed())
        }
    }

    @Test
    fun discoveryStatusIsProtectedAndDistinguishesUnknownFromFailure(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { base, _, _, _, client, _ ->
            val path = "$base/api/v1/discovery"
            val response = client.get(path)
            assertEquals(HttpStatusCode.OK, response.status)
            val view = json.parseToJsonElement(response.bodyAsText()).jsonObject
            assertEquals("unknown", view.getValue("reception").jsonPrimitive.content)
            assertEquals("pending", view.getValue("addresses").jsonPrimitive.content)
            assertFalse(view.containsKey("remote_address"))
            client.patch("$base/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"new_admin_password":"secret-room-pass"}}""")
            }
            assertEquals(HttpStatusCode.Unauthorized, client.get(path).status)
        }
    }

    @Test
    fun mirrorOfferDefaultsAndPersistsOnlySupportedChoices(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { base, _, _, _, client, _ ->
            suspend fun system() = json.parseToJsonElement(client.get("$base/api/v1/config").bodyAsText())
                .jsonObject.getValue("config").jsonObject.getValue("system").jsonObject
            suspend fun save(res: String, fps: String) = client.patch("$base/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"system":{"airplay_resolution":"$res","airplay_fps":"$fps"}}""")
            }.status
            assertEquals("auto", system().getValue("airplay_resolution").jsonPrimitive.content)
            assertEquals("auto", system().getValue("airplay_fps").jsonPrimitive.content)
            for (res in listOf("1080p","2k","4k","5k")) assertEquals(HttpStatusCode.OK, save(res,"60"))
            assertEquals(HttpStatusCode.BadRequest,save("8k","30"))
            assertEquals(HttpStatusCode.BadRequest,save("auto","120"))
        }
        withRunningServer(tempDir) { base, _, _, _, client, _ ->
            val saved = json.parseToJsonElement(client.get("$base/api/v1/config").bodyAsText())
                .jsonObject.getValue("config").jsonObject.getValue("system").jsonObject
            assertEquals("5k", saved.getValue("airplay_resolution").jsonPrimitive.content)
            assertEquals("60", saved.getValue("airplay_fps").jsonPrimitive.content)
        }
    }

    @Test
    fun discoveryModePersistsAndRejectsInvalidChanges(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { base, _, _, _, client, _ ->
            suspend fun read() = json.parseToJsonElement(client.get("$base/api/v1/config").bodyAsText())
                .jsonObject.getValue("config").jsonObject.getValue("system").jsonObject
                .getValue("discovery_mode").jsonPrimitive.content
            suspend fun change(mode: String) = client.patch("$base/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"system":{"discovery_mode":"$mode"}}""")
            }.status
            assertEquals("auto", read())
            for (mode in listOf("prefer_ipv4", "ipv4_only")) {
                assertEquals(HttpStatusCode.OK, change(mode))
                assertEquals(mode, read())
            }
            assertEquals(HttpStatusCode.BadRequest, change("unknown"))
            assertEquals("ipv4_only", read())
        }
        withRunningServer(tempDir) { base, _, _, _, client, _ ->
            assertTrue(client.get("$base/api/v1/config").bodyAsText().contains("ipv4_only"))
        }
    }

    @Test
    fun diagnosticsRequireExplicitPermissionIdleReceiverAndActiveEngine(@TempDir tempDir: Path) {
        val available = java.util.concurrent.atomic.AtomicReference<Boolean?>(true)
        withRunningServer(tempDir, diagnosticsAvailable = available::get) { baseUrl, _, _, coordinator, client, _ ->
            suspend fun bootstrap() = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            suspend fun security(params: String) = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{$params}}""")
            }
            assertTrue(client.get("$baseUrl/").bodyAsText().contains("toggle-diagnostics-enabled"))
            val initial = bootstrap()
            assertTrue(initial.getValue("diagnostics_supported").jsonPrimitive.boolean)
            assertFalse(initial.getValue("diagnostics_v1").jsonPrimitive.boolean)
            assertFalse(initial.getValue("diagnostics_pin_required").jsonPrimitive.boolean)
            val result = security(""""diagnostics_enabled":true, "cast_pin_enabled":true,"cast_pin_mode":"static","cast_pin_static":"4829"""")
            assertEquals(HttpStatusCode.OK, result.status)
            val ready = bootstrap()
            assertTrue(ready.getValue("diagnostics_v1").jsonPrimitive.boolean)
            assertTrue(ready.getValue("diagnostics_pin_required").jsonPrimitive.boolean)
            assertFalse(ready.containsKey("cast_pin_static"))
            assertFalse(ready.containsKey("active_pin"))
            available.set(null)
            assertFalse(bootstrap().getValue("diagnostics_supported").jsonPrimitive.boolean)
            assertFalse(bootstrap().getValue("diagnostics_v1").jsonPrimitive.boolean)
            available.set(false)
            assertFalse(bootstrap().getValue("diagnostics_v1").jsonPrimitive.boolean)
            available.set(true)
            assertEquals(HttpStatusCode.OK, security(""""diagnostics_enabled":false""").status)
            assertFalse(bootstrap().getValue("diagnostics_v1").jsonPrimitive.boolean)
            assertEquals(HttpStatusCode.OK, security(""""diagnostics_enabled":true,"cast_pin_enabled":false""").status)
            coordinator.requestAirPlayMirror("private-test-sender")
            assertFalse(bootstrap().getValue("diagnostics_v1").jsonPrimitive.boolean)
            assertEquals(HttpStatusCode.OK, security(""""new_admin_password":"secret-room-pass"""").status)
            assertEquals(HttpStatusCode.Unauthorized, security(""""diagnostics_enabled":false""").status)
        }
    }

    @Test
    fun publicBootstrapOmitsSenderWhileCasting(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, coordinator, client, _ ->
            coordinator.requestAirPlayMirror("private-test-sender")
            val body = client.get("$baseUrl/api/v1/bootstrap").bodyAsText()
            assertTrue(body.contains("CASTING_AP_MIRROR"))
            assertFalse(body.contains("private-test-sender"))
        }
    }

    @Test
    fun `serves SPA static assets bootstrap and enforces Bearer auth gate when admin password is set`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            // Static SPA root
            val htmlRes = client.get("$baseUrl/")
            assertEquals(HttpStatusCode.OK, htmlRes.status)
            assertTrue(htmlRes.bodyAsText().contains("QuickScreen 大屏配置台"))

            // Bootstrap when open (no admin password)
            val bootRes = client.get("$baseUrl/api/v1/bootstrap")
            assertEquals(HttpStatusCode.OK, bootRes.status)
            val boot = json.parseToJsonElement(bootRes.bodyAsText()).jsonObject
            assertFalse(boot["auth_required"]!!.jsonPrimitive.boolean)
            assertEquals("000-5CC", boot["quick_code"]!!.jsonPrimitive.content)
            assertEquals("IDLE", boot["cast_state"]!!.jsonPrimitive.content)
            assertEquals("3840x2160@60", boot["max_res"]!!.jsonPrimitive.content)
            assertEquals("", boot["codec_caps"]!!.jsonPrimitive.content)

            // Config accessible without token when password unset
            assertEquals(HttpStatusCode.OK, client.get("$baseUrl/api/v1/config").status)

            // Set admin password via PATCH
            val setPassRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"new_admin_password":"secret-room-pass"}}""")
            }
            assertEquals(HttpStatusCode.OK, setPassRes.status)

            // Bootstrap now indicates auth_required = true
            val bootLocked = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertTrue(bootLocked["auth_required"]!!.jsonPrimitive.boolean)

            // Protected endpoint returns 401 without Bearer token
            assertEquals(HttpStatusCode.Unauthorized, client.get("$baseUrl/api/v1/config").status)

            // Wrong password rejected
            val badLogin = client.post("$baseUrl/api/v1/auth/login") {
                contentType(ContentType.Application.Json)
                setBody("""{"password":"wrong"}""")
            }
            assertEquals(HttpStatusCode.Unauthorized, badLogin.status)

            // Correct password returns Bearer token
            val goodLogin = client.post("$baseUrl/api/v1/auth/login") {
                contentType(ContentType.Application.Json)
                setBody("""{"password":"secret-room-pass"}""")
            }
            assertEquals(HttpStatusCode.OK, goodLogin.status)
            val token = json.parseToJsonElement(goodLogin.bodyAsText()).jsonObject["token"]!!.jsonPrimitive.content
            assertTrue(token.isNotBlank())

            // Protected endpoint succeeds with valid Bearer token and redacts admin_password_hash
            val authedCfg = client.get("$baseUrl/api/v1/config") {
                header(HttpHeaders.Authorization, "Bearer $token")
            }
            assertEquals(HttpStatusCode.OK, authedCfg.status)
            val authedBody = json.parseToJsonElement(authedCfg.bodyAsText()).jsonObject
            assertTrue(authedBody["admin_password_set"]!!.jsonPrimitive.boolean)
            assertEquals(
                JsonNull,
                authedBody["config"]!!.jsonObject["security"]!!.jsonObject["admin_password_hash"],
            )
        }
    }

    @Test
    fun `updates config with bounds clamping triggers mDNS refresh and manages logo wallpapers and session disconnect`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, coordinator, client, mdnsNames ->
            // PATCH config with style values and room name
            val patchRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "brand": { "company_name": "Wujie Tech", "logo_height_dp": 200, "title_font_size_sp": 42 },
                      "room": { "room_name": "302 观澜会议室", "room_font_size_sp": 30 },
                      "display": { "layout": "guide", "card_theme": "auto", "info_align": "center", "time_font_size_sp": 80, "date_font_size_sp": 22 }
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(HttpStatusCode.OK, patchRes.status)
            val cfgObj = json.parseToJsonElement(patchRes.bodyAsText()).jsonObject["config"]!!.jsonObject
            assertEquals(160, cfgObj["brand"]!!.jsonObject["logo_height_dp"]!!.jsonPrimitive.int)
            assertEquals(42, cfgObj["brand"]!!.jsonObject["title_font_size_sp"]!!.jsonPrimitive.int)
            assertEquals("center", cfgObj["display"]!!.jsonObject["info_align"]!!.jsonPrimitive.content)
            assertEquals("302 观澜会议室", mdnsNames.last())

            // Upload Logo & fetch it back
            val pngBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3)
            val uploadLogo = client.post("$baseUrl/api/v1/media/logo") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                pngBytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "image/png")
                                    append(HttpHeaders.ContentDisposition, "filename=\"brand.png\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, uploadLogo.status)
            val logoFile = json.parseToJsonElement(uploadLogo.bodyAsText())
                .jsonObject["config"]!!.jsonObject["brand"]!!.jsonObject["logo_file"]!!.jsonPrimitive.content
            assertTrue(logoFile.startsWith("media/"))
            val fetchedLogo = client.get("$baseUrl/$logoFile").bodyAsBytes()
            assertArrayEquals(pngBytes, fetchedLogo)

            // Delete logo
            val delLogo = client.delete("$baseUrl/api/v1/media/logo")
            assertEquals(HttpStatusCode.OK, delLogo.status)

            // Upload 2 wallpapers, reorder, and delete one
            val wp1Bytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 1, 2)
            val wp2Bytes = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 3, 4)
            val uploadWps = client.post("$baseUrl/api/v1/media/wallpapers") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "files",
                                wp1Bytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "image/jpeg")
                                    append(HttpHeaders.ContentDisposition, "filename=\"poster1.jpg\"")
                                },
                            )
                            append(
                                "files",
                                wp2Bytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "image/jpeg")
                                    append(HttpHeaders.ContentDisposition, "filename=\"poster2.jpg\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, uploadWps.status)
            val wpItems = json.parseToJsonElement(uploadWps.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject["items"]!!.jsonArray
            val ids = wpItems.map { it.jsonObject["id"]!!.jsonPrimitive.content }
            assertTrue(ids.size >= 2)

            val reversed = ids.reversed()
            val reorderRes = client.put("$baseUrl/api/v1/media/wallpapers/order") {
                contentType(ContentType.Application.Json)
                setBody("""{"ids":[${reversed.joinToString(",") { "\"$it\"" }}]}""")
            }
            assertEquals(HttpStatusCode.OK, reorderRes.status)
            val reorderedIds = json.parseToJsonElement(reorderRes.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject["items"]!!.jsonArray
                .map { it.jsonObject["id"]!!.jsonPrimitive.content }
            assertEquals(reversed, reorderedIds)

            val deleteWp = client.delete("$baseUrl/api/v1/media/wallpapers/${reversed.first()}")
            assertEquals(HttpStatusCode.OK, deleteWp.status)
            val afterDeleteIds = json.parseToJsonElement(deleteWp.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject["items"]!!.jsonArray
                .map { it.jsonObject["id"]!!.jsonPrimitive.content }
            assertFalse(reversed.first() in afterDeleteIds)

            // Active cast session disconnected via POST /api/v1/session/disconnect
            coordinator.requestQsdSession(IncomingQsdSession("mac-1", "Presenter Mac"))
            assertEquals(CastState.CASTING_QSD, coordinator.state.value.state)
            val discRes = client.post("$baseUrl/api/v1/session/disconnect")
            assertEquals(HttpStatusCode.OK, discRes.status)
            assertEquals(CastState.IDLE, coordinator.state.value.state)
        }
    }

    @Test
    fun `supports backup export import keep_room_name update check and APK upload validation`(@TempDir tempDir: Path) {
        val installedApks = mutableListOf<Path>()
        withRunningServer(tempDir, onApkInstalled = { installedApks.add(it) }) { baseUrl, _, _, _, client, _ ->
            // Configure brand & room 301
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"brand":{"company_name":"Clone Corp","logo_height_dp":88},"room":{"room_name":"301 会议室"}}""")
            }
            // Export .qsbackup.zip
            val exportRes = client.get("$baseUrl/api/v1/backup/export")
            assertEquals(HttpStatusCode.OK, exportRes.status)
            val backupBytes = exportRes.bodyAsBytes()
            assertTrue(backupBytes.size > 4 && backupBytes[0] == 0x50.toByte() && backupBytes[1] == 0x4B.toByte())

            // Change current TV to room 302 with different brand, then import backup with keep_room_name=true
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"brand":{"company_name":"Temporary","logo_height_dp":32},"room":{"room_name":"302 观澜会议室"}}""")
            }
            val importRes = client.post("$baseUrl/api/v1/backup/import?keep_room_name=true") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                backupBytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "application/zip")
                                    append(HttpHeaders.ContentDisposition, "filename=\"clone.qsbackup.zip\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, importRes.status)
            val importedCfg = json.parseToJsonElement(importRes.bodyAsText()).jsonObject["config"]!!.jsonObject
            assertEquals("Clone Corp", importedCfg["brand"]!!.jsonObject["company_name"]!!.jsonPrimitive.content)
            assertEquals(88, importedCfg["brand"]!!.jsonObject["logo_height_dp"]!!.jsonPrimitive.int)
            assertEquals("302 观澜会议室", importedCfg["room"]!!.jsonObject["room_name"]!!.jsonPrimitive.content)

            // Update check
            val checkRes = client.get("$baseUrl/api/v1/update/check")
            assertEquals(HttpStatusCode.OK, checkRes.status)
            val checkJson = json.parseToJsonElement(checkRes.bodyAsText()).jsonObject
            assertTrue(checkJson["update_available"]!!.jsonPrimitive.boolean)
            assertEquals("1.1.0", checkJson["latest_version"]!!.jsonPrimitive.content)

            // Upload invalid APK -> 400
            val badApkRes = client.post("$baseUrl/api/v1/update/upload-apk") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                "not-an-apk".toByteArray(),
                                Headers.build {
                                    append(HttpHeaders.ContentType, "application/vnd.android.package-archive")
                                    append(HttpHeaders.ContentDisposition, "filename=\"bad.apk\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.BadRequest, badApkRes.status)
            assertTrue(installedApks.isEmpty())

            // Upload valid APK -> 200 and installer callback triggered
            val validApkBytes = buildSyntheticApk("com.quickscreen.tv")
            val goodApkRes = client.post("$baseUrl/api/v1/update/upload-apk") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                validApkBytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "application/vnd.android.package-archive")
                                    append(HttpHeaders.ContentDisposition, "filename=\"QuickScreen-TV-v1.1.0.apk\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, goodApkRes.status)
            assertEquals(1, installedApks.size)
        }
    }

    @Test
    fun `streams STATE_SNAPSHOT and live PREVIEW_BRAND_STYLE over real WebSocket`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { _, wsUrl, server, _, client, _ ->
            client.webSocket(wsUrl) {
                // 1. Immediately receives initial STATE_SNAPSHOT
                val initialFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val snap = json.parseToJsonElement(initialFrame.readText()).jsonObject
                assertEquals("STATE_SNAPSHOT", snap["type"]!!.jsonPrimitive.content)
                assertEquals("192.168.1.88", snap["lan_ip"]!!.jsonPrimitive.content)
                assertEquals("000-5CC", snap["quick_code"]!!.jsonPrimitive.content)

                // 2. Send live PREVIEW_BRAND_STYLE with all live controls including right-panel layout & opacity
                send(
                    Frame.Text(
                        """
                        {
                          "type": "PREVIEW_BRAND_STYLE",
                          "logo_height_dp": 112,
                          "title_font_size_sp": 48,
                          "time_font_size_sp": 84,
                          "date_font_size_sp": 24,
                          "room_font_size_sp": 34,
                          "info_align": "center",
                          "panel_width_pct": 46,
                          "panel_margin_top_dp": 18,
                          "panel_margin_bottom_dp": 40,
                          "panel_margin_left_dp": 12,
                          "panel_margin_right_dp": 44,
                          "panel_bg_opacity_pct": 55
                        }
                        """.trimIndent(),
                    ),
                )

                val previewFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val previewJson = json.parseToJsonElement(previewFrame.readText()).jsonObject
                assertEquals("PREVIEW_BRAND_STYLE", previewJson["type"]!!.jsonPrimitive.content)
                assertEquals(112, previewJson["logo_height_dp"]!!.jsonPrimitive.int)
                assertEquals(48, previewJson["title_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(84, previewJson["time_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(24, previewJson["date_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(34, previewJson["room_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals("center", previewJson["info_align"]!!.jsonPrimitive.content)
                assertEquals(46, previewJson["panel_width_pct"]!!.jsonPrimitive.int)
                assertEquals(18, previewJson["panel_margin_top_dp"]!!.jsonPrimitive.int)
                assertEquals(40, previewJson["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
                assertEquals(12, previewJson["panel_margin_left_dp"]!!.jsonPrimitive.int)
                assertEquals(44, previewJson["panel_margin_right_dp"]!!.jsonPrimitive.int)
                assertEquals(55, previewJson["panel_bg_opacity_pct"]!!.jsonPrimitive.int)

                val live = server.liveBrandPreview.value
                assertNotNull(live)
                assertEquals(112, live!!.logoHeightDp)
                assertEquals(48, live.titleFontSizeSp)
                assertEquals(84, live.timeFontSizeSp)
                assertEquals(24, live.dateFontSizeSp)
                assertEquals(34, live.roomFontSizeSp)
                assertEquals("center", live.infoAlign)
                assertEquals(46, live.panelWidthPct)
                assertEquals(18, live.panelMarginTopDp)
                assertEquals(40, live.panelMarginBottomDp)
                assertEquals(12, live.panelMarginLeftDp)
                assertEquals(44, live.panelMarginRightDp)
                assertEquals(55, live.panelBgOpacityPct)

                // 3. Out-of-bounds PREVIEW_BRAND_STYLE values are clamped before broadcast
                send(
                    Frame.Text(
                        """
                        {
                          "type": "PREVIEW_BRAND_STYLE",
                          "logo_height_dp": 500,
                          "title_font_size_sp": 5,
                          "time_font_size_sp": 200,
                          "date_font_size_sp": 2,
                          "room_font_size_sp": 100,
                          "info_align": "right",
                          "panel_width_pct": 99,
                          "panel_margin_top_dp": -10,
                          "panel_margin_bottom_dp": 150,
                          "panel_margin_left_dp": -5,
                          "panel_margin_right_dp": 200,
                          "panel_bg_opacity_pct": 180
                        }
                        """.trimIndent(),
                    ),
                )
                val clampedFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val clampedJson = json.parseToJsonElement(clampedFrame.readText()).jsonObject
                assertEquals(160, clampedJson["logo_height_dp"]!!.jsonPrimitive.int)
                assertEquals(18, clampedJson["title_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(96, clampedJson["time_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(12, clampedJson["date_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals(48, clampedJson["room_font_size_sp"]!!.jsonPrimitive.int)
                assertEquals("left", clampedJson["info_align"]!!.jsonPrimitive.content)
                assertEquals(58, clampedJson["panel_width_pct"]!!.jsonPrimitive.int)
                assertEquals(0, clampedJson["panel_margin_top_dp"]!!.jsonPrimitive.int)
                assertEquals(96, clampedJson["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
                assertEquals(0, clampedJson["panel_margin_left_dp"]!!.jsonPrimitive.int)
                assertEquals(96, clampedJson["panel_margin_right_dp"]!!.jsonPrimitive.int)
                assertEquals(100, clampedJson["panel_bg_opacity_pct"]!!.jsonPrimitive.int)

                // 4. Legacy PREVIEW_BRAND_STYLE omitting panel_* and qr_* fields falls back to defaults
                send(
                    Frame.Text(
                        """
                        {
                          "type": "PREVIEW_BRAND_STYLE",
                          "logo_height_dp": 60
                        }
                        """.trimIndent(),
                    ),
                )
                val legacyFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val legacyJson = json.parseToJsonElement(legacyFrame.readText()).jsonObject
                assertEquals(38, legacyJson["panel_width_pct"]!!.jsonPrimitive.int)
                assertEquals(32, legacyJson["panel_margin_top_dp"]!!.jsonPrimitive.int)
                assertEquals(32, legacyJson["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
                assertEquals(24, legacyJson["panel_margin_left_dp"]!!.jsonPrimitive.int)
                assertEquals(32, legacyJson["panel_margin_right_dp"]!!.jsonPrimitive.int)
                assertEquals(78, legacyJson["panel_bg_opacity_pct"]!!.jsonPrimitive.int)
                assertEquals(30, legacyJson["qr_size_dp"]!!.jsonPrimitive.int)
                assertTrue(legacyJson["qr_show_text"]!!.jsonPrimitive.boolean)
            }
        }
    }

    @Test
    fun `loading scale defaults to 50 and survives unrelated display changes`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            assertTrue(client.get("$baseUrl/").bodyAsText().contains("""id="slider-loading-scale" type="range" min="40" max="120" value="50""""))
            for ((scale, expected) in listOf(null to 50, 63 to 63, null to 63, 1 to 40, 150 to 120)) {
                val response = client.patch("$baseUrl/api/v1/config") {
                    contentType(ContentType.Application.Json)
                    val display = if (scale == null) """{"qr_size_dp":60}""" else """{"loading_scale_pct":$scale}"""
                    setBody("""{"display":$display}""")
                }
                assertEquals(HttpStatusCode.OK, response.status)
                val display = json.parseToJsonElement(response.bodyAsText()).jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
                assertEquals(expected, display["loading_scale_pct"]!!.jsonPrimitive.int)
            }
        }
    }

    @Test
    fun `persists and clamps qr_size_dp and qr_show_text via PATCH config streams WS preview and serves QR controls`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, wsUrl, server, _, client, _ ->
            // Verify static web-admin HTML includes the bottom-left QR style card controls
            val html = client.get("$baseUrl/").bodyAsText()
            assertTrue(html.contains("左下角配置二维码样式"))
            assertTrue(html.contains("toggle-brand-show-qr"))
            assertTrue(html.contains("qr-text-segment"))
            assertTrue(html.contains("""data-qr-text="true""""))
            assertTrue(html.contains("""data-qr-text="false""""))
            assertTrue(html.contains("""id="slider-qr-size" type="range" min="24""""))
            assertTrue(html.contains("val-qr-size"))

            // 1. Valid PATCH updates qr_size_dp and qr_show_text
            val validPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"display":{"qr_size_dp":132,"qr_show_text":false}}""")
            }
            assertEquals(HttpStatusCode.OK, validPatch.status)
            val disp1 = json.parseToJsonElement(validPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(132, disp1["qr_size_dp"]!!.jsonPrimitive.int)
            assertFalse(disp1["qr_show_text"]!!.jsonPrimitive.boolean)

            // 2a. Valid lower bound PATCH persists qr_size_dp=24 and preserves qr_show_text=false
            val minPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"display":{"qr_size_dp":24}}""")
            }
            assertEquals(HttpStatusCode.OK, minPatch.status)
            val dispMin = json.parseToJsonElement(minPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(24, dispMin["qr_size_dp"]!!.jsonPrimitive.int)
            assertFalse(dispMin["qr_show_text"]!!.jsonPrimitive.boolean)

            // 2b. Partial PATCH clamps low qr_size_dp to 24 and preserves qr_show_text=false
            val lowPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"display":{"qr_size_dp":12}}""")
            }
            assertEquals(HttpStatusCode.OK, lowPatch.status)
            val disp2 = json.parseToJsonElement(lowPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(24, disp2["qr_size_dp"]!!.jsonPrimitive.int)
            assertFalse(disp2["qr_show_text"]!!.jsonPrimitive.boolean)

            // 3. Partial PATCH clamps high qr_size_dp to 180 and toggles qr_show_text back to true
            val highPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"display":{"qr_size_dp":300,"qr_show_text":true}}""")
            }
            assertEquals(HttpStatusCode.OK, highPatch.status)
            val disp3 = json.parseToJsonElement(highPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(180, disp3["qr_size_dp"]!!.jsonPrimitive.int)
            assertTrue(disp3["qr_show_text"]!!.jsonPrimitive.boolean)

            // 4. WebSocket PREVIEW_BRAND_STYLE carries and clamps qr_size_dp and qr_show_text
            client.webSocket(wsUrl) {
                // Consume initial STATE_SNAPSHOT
                withTimeout(5_000) { incoming.receive() as Frame.Text }

                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","qr_size_dp":140,"qr_show_text":false}""",
                    ),
                )
                val frame1 = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val json1 = json.parseToJsonElement(frame1.readText()).jsonObject
                assertEquals(140, json1["qr_size_dp"]!!.jsonPrimitive.int)
                assertFalse(json1["qr_show_text"]!!.jsonPrimitive.boolean)
                assertEquals(140, server.liveBrandPreview.value?.qrSizeDp)
                assertEquals(false, server.liveBrandPreview.value?.qrShowText)

                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","qr_size_dp":24,"qr_show_text":false}""",
                    ),
                )
                val frameMin = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val jsonMin = json.parseToJsonElement(frameMin.readText()).jsonObject
                assertEquals(24, jsonMin["qr_size_dp"]!!.jsonPrimitive.int)
                assertFalse(jsonMin["qr_show_text"]!!.jsonPrimitive.boolean)

                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","qr_size_dp":10,"qr_show_text":true}""",
                    ),
                )
                val frame2 = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val json2 = json.parseToJsonElement(frame2.readText()).jsonObject
                assertEquals(24, json2["qr_size_dp"]!!.jsonPrimitive.int)
                assertTrue(json2["qr_show_text"]!!.jsonPrimitive.boolean)

                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","qr_size_dp":500,"qr_show_text":false}""",
                    ),
                )
                val frame3 = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val json3 = json.parseToJsonElement(frame3.readText()).jsonObject
                assertEquals(180, json3["qr_size_dp"]!!.jsonPrimitive.int)
                assertFalse(json3["qr_show_text"]!!.jsonPrimitive.boolean)
            }
        }
    }

    @Test
    fun `persists and clamps panel layout and opacity via PATCH config and serves updated web-admin controls`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            // Verify static web-admin HTML includes all 6 new sliders and reset button
            val html = client.get("$baseUrl/").bodyAsText()
            assertTrue(html.contains("slider-panel-width"))
            assertTrue(html.contains("slider-panel-opacity"))
            assertTrue(html.contains("slider-panel-top"))
            assertTrue(html.contains("slider-panel-bottom"))
            assertTrue(html.contains("slider-panel-left"))
            assertTrue(html.contains("slider-panel-right"))
            assertTrue(html.contains("btn-reset-panel-style"))

            // 1. Valid PATCH updates all 6 fields
            val validPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "display": {
                        "panel_width_pct": 44,
                        "panel_margin_top_dp": 16,
                        "panel_margin_bottom_dp": 20,
                        "panel_margin_left_dp": 10,
                        "panel_margin_right_dp": 48,
                        "panel_bg_opacity_pct": 35
                      }
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(HttpStatusCode.OK, validPatch.status)
            val disp1 = json.parseToJsonElement(validPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(44, disp1["panel_width_pct"]!!.jsonPrimitive.int)
            assertEquals(16, disp1["panel_margin_top_dp"]!!.jsonPrimitive.int)
            assertEquals(20, disp1["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
            assertEquals(10, disp1["panel_margin_left_dp"]!!.jsonPrimitive.int)
            assertEquals(48, disp1["panel_margin_right_dp"]!!.jsonPrimitive.int)
            assertEquals(35, disp1["panel_bg_opacity_pct"]!!.jsonPrimitive.int)

            // 2. Partial PATCH preserves untouched panel fields and clamps out-of-range values
            val partialPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody(
                    """
                    {
                      "display": {
                        "panel_width_pct": 12,
                        "panel_margin_top_dp": 140,
                        "panel_bg_opacity_pct": -15
                      }
                    }
                    """.trimIndent(),
                )
            }
            assertEquals(HttpStatusCode.OK, partialPatch.status)
            val disp2 = json.parseToJsonElement(partialPatch.bodyAsText())
                .jsonObject["config"]!!.jsonObject["display"]!!.jsonObject
            assertEquals(24, disp2["panel_width_pct"]!!.jsonPrimitive.int)
            assertEquals(96, disp2["panel_margin_top_dp"]!!.jsonPrimitive.int)
            assertEquals(20, disp2["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
            assertEquals(10, disp2["panel_margin_left_dp"]!!.jsonPrimitive.int)
            assertEquals(48, disp2["panel_margin_right_dp"]!!.jsonPrimitive.int)
            assertEquals(0, disp2["panel_bg_opacity_pct"]!!.jsonPrimitive.int)
        }
    }

    @Test
    fun `wallpaper motion and UHD toggles are independent and served in web-admin`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            val html = client.get("$baseUrl/").bodyAsText()
            assertTrue(html.contains("toggle-wallpaper-motion"))
            assertTrue(html.contains("toggle-wallpaper-uhd"))
            assertTrue(html.contains("toggle-wallpaper-hdr"))

            val initialCfg = json.parseToJsonElement(client.get("$baseUrl/api/v1/config").bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject
            assertTrue(initialCfg["dynamic_motion"]!!.jsonPrimitive.boolean)
            assertTrue(initialCfg["hdr_enabled"]!!.jsonPrimitive.boolean)
            assertTrue(initialCfg["uhd_decode"]!!.jsonPrimitive.boolean)

            // Replay the single-field PATCH sent by the browser, including a fresh read.
            for (enabled in listOf(false, true)) {
                val response = client.patch("$baseUrl/api/v1/config") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"wallpapers":{"hdr_enabled":$enabled}}""")
                }
                assertEquals(HttpStatusCode.OK, response.status)
                val expected = initialCfg + ("hdr_enabled" to kotlinx.serialization.json.JsonPrimitive(enabled))
                for (body in listOf(response.bodyAsText(), client.get("$baseUrl/api/v1/config").bodyAsText())) {
                    val config = json.parseToJsonElement(body).jsonObject["config"]!!.jsonObject
                    assertEquals(expected, config["wallpapers"]!!.jsonObject.toMap())
                }
            }

            val offRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"wallpapers":{"dynamic_motion":false,"uhd_decode":false,"hdr_enabled":false}}""")
            }
            assertEquals(HttpStatusCode.OK, offRes.status)
            val offWallpapers = json.parseToJsonElement(offRes.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject
            assertFalse(offWallpapers["dynamic_motion"]!!.jsonPrimitive.boolean)
            assertFalse(offWallpapers["uhd_decode"]!!.jsonPrimitive.boolean)

            // Changing the decode setting must leave motion and slideshow settings alone.
            val uhdOnly = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"wallpapers":{"uhd_decode":true}}""")
            }
            val changed = json.parseToJsonElement(uhdOnly.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject
            assertTrue(changed["uhd_decode"]!!.jsonPrimitive.boolean)
            assertFalse(changed["dynamic_motion"]!!.jsonPrimitive.boolean)
            assertFalse(changed["hdr_enabled"]!!.jsonPrimitive.boolean)
            assertEquals(initialCfg["items"], changed["items"])
            assertEquals(initialCfg["interval_sec"], changed["interval_sec"])

            // Partial patch on fit_mode preserves both switches.
            val partialRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"wallpapers":{"fit_mode":"contain"}}""")
            }
            assertEquals(HttpStatusCode.OK, partialRes.status)
            val partialWallpapers = json.parseToJsonElement(partialRes.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject
            assertEquals("contain", partialWallpapers["fit_mode"]!!.jsonPrimitive.content)
            assertFalse(partialWallpapers["dynamic_motion"]!!.jsonPrimitive.boolean)
            assertTrue(partialWallpapers["uhd_decode"]!!.jsonPrimitive.boolean)

            val onRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"wallpapers":{"dynamic_motion":true,"uhd_decode":true}}""")
            }
            assertEquals(HttpStatusCode.OK, onRes.status)
            val onWallpapers = json.parseToJsonElement(onRes.bodyAsText())
                .jsonObject["config"]!!.jsonObject["wallpapers"]!!.jsonObject
            assertTrue(onWallpapers["dynamic_motion"]!!.jsonPrimitive.boolean)
            assertTrue(onWallpapers["uhd_decode"]!!.jsonPrimitive.boolean)
        }
    }

    @Test
    fun `toggles system show_diagnostics_hud via PATCH config defaulting to false and serves toggle in web-admin`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            val html = client.get("$baseUrl/").bodyAsText()
            assertTrue(html.contains("toggle-diagnostics-hud"))

            val initialSys = json.parseToJsonElement(client.get("$baseUrl/api/v1/config").bodyAsText())
                .jsonObject["config"]!!.jsonObject["system"]!!.jsonObject
            assertFalse(initialSys["show_diagnostics_hud"]!!.jsonPrimitive.boolean)

            val onRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"system":{"show_diagnostics_hud":true}}""")
            }
            assertEquals(HttpStatusCode.OK, onRes.status)
            val onBody = json.parseToJsonElement(onRes.bodyAsText()).jsonObject
            val onVer = onBody["config_version"]!!.jsonPrimitive.int
            assertTrue(onBody["config"]!!.jsonObject["system"]!!.jsonObject["show_diagnostics_hud"]!!.jsonPrimitive.boolean)

            // Partial patch on keep_screen_on preserves show_diagnostics_hud = true
            val partialRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"system":{"keep_screen_on":false}}""")
            }
            assertEquals(HttpStatusCode.OK, partialRes.status)
            val partialSys = json.parseToJsonElement(partialRes.bodyAsText())
                .jsonObject["config"]!!.jsonObject["system"]!!.jsonObject
            assertFalse(partialSys["keep_screen_on"]!!.jsonPrimitive.boolean)
            assertTrue(partialSys["show_diagnostics_hud"]!!.jsonPrimitive.boolean)

            val offRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"system":{"show_diagnostics_hud":false}}""")
            }
            assertEquals(HttpStatusCode.OK, offRes.status)
            val offBody = json.parseToJsonElement(offRes.bodyAsText()).jsonObject
            assertTrue(offBody["config_version"]!!.jsonPrimitive.int > onVer)
            assertFalse(offBody["config"]!!.jsonObject["system"]!!.jsonObject["show_diagnostics_hud"]!!.jsonPrimitive.boolean)
        }
    }

    @Test
    fun `rejects zip-slip backup uploads via HTTP and enforces WS token gate when password set`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, wsUrl, _, _, client, _ ->
            // Zip-slip upload returns 400 Bad Request
            val maliciousZip = ByteArrayOutputStream().apply {
                ZipOutputStream(this).use { zos ->
                    zos.putNextEntry(ZipEntry("config.json"))
                    zos.write("{}".toByteArray())
                    zos.closeEntry()
                    zos.putNextEntry(ZipEntry("../../escape.txt"))
                    zos.write("bad".toByteArray())
                    zos.closeEntry()
                }
            }.toByteArray()

            val zipSlipRes = client.post("$baseUrl/api/v1/backup/import?keep_room_name=true") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                maliciousZip,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "application/zip")
                                    append(HttpHeaders.ContentDisposition, "filename=\"evil.qsbackup.zip\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.BadRequest, zipSlipRes.status)

            // Enable admin password -> WS without AUTH message (even with query ?token=) is rejected;
            // WS authenticating via initial {"type":"AUTH","token":"..."} succeeds and is closed immediately on revocation!
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"new_admin_password":"ws-password"}}""")
            }
            val loginJson = json.parseToJsonElement(
                client.post("$baseUrl/api/v1/auth/login") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"password":"ws-password"}""")
                }.bodyAsText(),
            ).jsonObject
            val token = loginJson["token"]!!.jsonPrimitive.content

            // Query-string token alone MUST NOT authenticate WS
            var queryTokenGotSnapshot = false
            client.webSocket("$wsUrl?token=$token") {
                send(Frame.Text("""{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":80}"""))
                val frame = withTimeout(5_000) { incoming.receiveCatching().getOrNull() }
                if (frame is Frame.Text && frame.readText().contains("STATE_SNAPSHOT")) {
                    queryTokenGotSnapshot = true
                }
            }
            assertFalse(queryTokenGotSnapshot)

            // Initial AUTH message authenticates WS and receives STATE_SNAPSHOT
            client.webSocket(wsUrl) {
                send(Frame.Text("""{"type":"AUTH","token":"$token"}"""))
                val frame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val snap = json.parseToJsonElement(frame.readText()).jsonObject
                assertEquals("STATE_SNAPSHOT", snap["type"]!!.jsonPrimitive.content)
            }
        }
    }

    @Test
    fun `clears custom_broadcast_name via null empty string or clear flag and rejects invalid static PIN`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, _, client, _ ->
            // Set room name & custom broadcast name
            val setRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"302 观澜会议室","custom_broadcast_name":"展厅电视"}}""")
            }
            assertEquals(HttpStatusCode.OK, setRes.status)
            assertEquals(
                "展厅电视",
                json.parseToJsonElement(setRes.bodyAsText()).jsonObject["broadcast_name"]!!.jsonPrimitive.content,
            )

            // Omitting custom_broadcast_name preserves it
            val keepRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"303 晨曦会议室"}}""")
            }
            assertEquals(
                "展厅电视",
                json.parseToJsonElement(keepRes.bodyAsText()).jsonObject["broadcast_name"]!!.jsonPrimitive.content,
            )

            // Explicit JSON null clears custom_broadcast_name back to room_name
            val clearNullRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"custom_broadcast_name":null}}""")
            }
            assertEquals(HttpStatusCode.OK, clearNullRes.status)
            assertEquals(
                "303 晨曦会议室",
                json.parseToJsonElement(clearNullRes.bodyAsText()).jsonObject["broadcast_name"]!!.jsonPrimitive.content,
            )

            // Re-set and clear via empty string ""
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"custom_broadcast_name":"临时名"}}""")
            }
            val clearEmptyRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"custom_broadcast_name":""}}""")
            }
            assertEquals(
                "303 晨曦会议室",
                json.parseToJsonElement(clearEmptyRes.bodyAsText()).jsonObject["broadcast_name"]!!.jsonPrimitive.content,
            )

            // Re-set and clear via clear_custom_broadcast_name: true
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"custom_broadcast_name":"临时名2"}}""")
            }
            val clearFlagRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"clear_custom_broadcast_name":true}}""")
            }
            assertEquals(
                "303 晨曦会议室",
                json.parseToJsonElement(clearFlagRes.bodyAsText()).jsonObject["broadcast_name"]!!.jsonPrimitive.content,
            )

            // Set valid static PIN, then verify invalid PIN returns 400 and preserves valid PIN
            val okPin = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"cast_pin_enabled":true,"cast_pin_mode":"static","cast_pin_static":"7391"}}""")
            }
            assertEquals(HttpStatusCode.OK, okPin.status)

            val badPin = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"cast_pin_static":"12"}}""")
            }
            assertEquals(HttpStatusCode.BadRequest, badPin.status)

            val afterBad = json.parseToJsonElement(client.get("$baseUrl/api/v1/config").bodyAsText()).jsonObject
            assertEquals(
                "7391",
                afterBad["config"]!!.jsonObject["security"]!!.jsonObject["cast_pin_static"]!!.jsonPrimitive.content,
            )
        }
    }

    @Test
    fun `enforces same-origin CORS policy immediately closes revoked WS sessions and cleans up stale or disconnected previews`(@TempDir tempDir: Path) {
        withRunningServer(
            tempDir = tempDir,
            maxWallpaperWidthProvider = { 1920 },
            maxWallpaperHeightProvider = { 1080 },
            previewIdleTimeoutMs = 250L,
        ) { baseUrl, wsUrl, server, _, client, _ ->
            // Dynamic wallpaper resolution provider reflected in bootstrap
            val boot = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertEquals(1920, boot["max_wallpaper_width"]!!.jsonPrimitive.int)
            assertEquals(1080, boot["max_wallpaper_height"]!!.jsonPrimitive.int)

            // Cross-origin request is blocked with 403 and no wildcard ACAO header
            val evilRes = client.get("$baseUrl/api/v1/config") {
                header(HttpHeaders.Origin, "https://evil.example.com")
            }
            assertEquals(HttpStatusCode.Forbidden, evilRes.status)
            assertNull(evilRes.headers[HttpHeaders.AccessControlAllowOrigin])

            // Stale PREVIEW_BRAND_STYLE with older config_version is ignored, and disconnect clears preview
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"brand":{"company_name":"V2"}}""")
            }
            client.webSocket(wsUrl) {
                val snapFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val currentVer = json.parseToJsonElement(snapFrame.readText()).jsonObject["config_version"]!!.jsonPrimitive.int

                // Send stale preview (version < currentVer) -> ignored
                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":140,"config_version":${currentVer - 1},"client_id":"tab-a"}""",
                    ),
                )
                delay(50)
                assertNull(server.liveBrandPreview.value)

                // Send valid current-version preview -> accepted
                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":128,"config_version":$currentVer,"client_id":"tab-a"}""",
                    ),
                )
                val acceptedFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                assertTrue(acceptedFrame.readText().contains("PREVIEW_BRAND_STYLE"))
                assertEquals(128, server.liveBrandPreview.value?.logoHeightDp)

                // Idle timeout clears preview automatically
                delay(400)
                assertNull(server.liveBrandPreview.value)

                // Send again then disconnect -> disconnect immediately clears preview
                send(
                    Frame.Text(
                        """{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":120,"config_version":$currentVer,"client_id":"tab-a"}""",
                    ),
                )
                withTimeout(5_000) { incoming.receive() as Frame.Text }
                assertEquals(120, server.liveBrandPreview.value?.logoHeightDp)
            }
            // Wait briefly for server disconnect handler
            delay(100)
            assertNull(server.liveBrandPreview.value)

            // Active WS session is immediately closed when revokeAllAuthSessions() or password change runs
            client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"new_admin_password":"pw-1"}}""")
            }
            val tok1 = json.parseToJsonElement(
                client.post("$baseUrl/api/v1/auth/login") {
                    contentType(ContentType.Application.Json)
                    setBody("""{"password":"pw-1"}""")
                }.bodyAsText(),
            ).jsonObject["token"]!!.jsonPrimitive.content

            var closedByRevocation = false
            client.webSocket(wsUrl) {
                send(Frame.Text("""{"type":"AUTH","token":"$tok1"}"""))
                withTimeout(5_000) { incoming.receive() as Frame.Text } // initial snapshot
                // Remote reset / password change revokes all sessions
                server.revokeAllAuthSessions("Admin password reset")
                val next = withTimeout(5_000) { incoming.receiveCatching() }
                closedByRevocation = next.isClosed || next.getOrNull() is Frame.Close
            }
            assertTrue(closedByRevocation)
        }
    }

    @Test
    fun `enforces managed pairing end-to-end isolating browsers blocking unauthorized WS previews and closing on revoke`(@TempDir tempDir: Path) {
        val pairingRegistry = ManagedPairingRegistry()
        withRunningServer(tempDir, pairingRegistry = pairingRegistry) { baseUrl, wsUrl, server, coordinator, client, _ ->
            // 1. Family mode (default): zero-friction toggle of managed_pairing_required = true
            val enableRes = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"security":{"managed_pairing_required":true}}""")
            }
            assertEquals(HttpStatusCode.OK, enableRes.status)

            // Bootstrap reflects managed_pairing_required = true, pairing_authorized = false, plus snapshot fields
            coordinator.onExternalQsdStarted("s-boot", "MacBook", "h264", "mirror", 1920, 1080, 60, true)
            coordinator.markFirstFrameRendered(true)
            coordinator.onExternalQsdGraceStarted("s-boot", 12)

            val bootUnpaired = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertTrue(bootUnpaired["managed_pairing_required"]!!.jsonPrimitive.boolean)
            assertFalse(bootUnpaired["pairing_authorized"]!!.jsonPrimitive.boolean)
            assertEquals(JsonNull, bootUnpaired["pairing_session"])
            assertTrue(bootUnpaired["has_first_frame"]!!.jsonPrimitive.boolean)
            assertTrue(bootUnpaired["app_in_foreground"]!!.jsonPrimitive.boolean)
            assertTrue(bootUnpaired["grace_remaining_sec"]!!.jsonPrimitive.int in 1..12)

            // 2. Unpaired Browser B is blocked with 403 Forbidden on mutating REST calls
            val blockedPatch = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"Hijacked Room"}}""")
            }
            assertEquals(HttpStatusCode.Forbidden, blockedPatch.status)
            assertEquals(HttpStatusCode.Forbidden, client.post("$baseUrl/api/v1/session/disconnect").status)

            // Unpaired WS preview is blocked and receives PREVIEW_REJECTED
            client.webSocket(wsUrl) {
                val initSnap = json.parseToJsonElement((withTimeout(5_000) { incoming.receive() as Frame.Text }).readText()).jsonObject
                assertTrue(initSnap["managed_pairing_required"]!!.jsonPrimitive.boolean)
                assertFalse(initSnap["pairing_authorized"]!!.jsonPrimitive.boolean)
                assertTrue(initSnap["has_first_frame"]!!.jsonPrimitive.boolean)
                assertTrue(initSnap["app_in_foreground"]!!.jsonPrimitive.boolean)

                send(Frame.Text("""{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":120}"""))
                val rejectedFrame = withTimeout(5_000) { incoming.receive() as Frame.Text }
                val rejectedJson = json.parseToJsonElement(rejectedFrame.readText()).jsonObject
                assertEquals("PREVIEW_REJECTED", rejectedJson["type"]!!.jsonPrimitive.content)
                assertNull(server.liveBrandPreview.value)
            }

            coordinator.updateAppForeground(false)
            val background = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertFalse(background["app_in_foreground"]!!.jsonPrimitive.boolean)
            assertFalse(background["has_first_frame"]!!.jsonPrimitive.boolean)
            assertEquals("IDLE", background["cast_state"]!!.jsonPrimitive.content)
            assertEquals(0, background["grace_remaining_sec"]!!.jsonPrimitive.int)

            // 3. Browser A creates a pairing request -> pending -> TV approves -> Browser A polls approved token
            val reqRes = client.post("$baseUrl/api/v1/pairing/request") {
                contentType(ContentType.Application.Json)
                setBody("""{"client_label":"Browser A"}""")
            }
            assertEquals(HttpStatusCode.OK, reqRes.status)
            val reqJson = json.parseToJsonElement(reqRes.bodyAsText()).jsonObject
            val requestId = reqJson["request_id"]!!.jsonPrimitive.content
            val pollSecret = reqJson["poll_secret"]!!.jsonPrimitive.content
            assertEquals(6, reqJson["verification_code"]!!.jsonPrimitive.content.length)

            // Poll with wrong secret returns 404
            val wrongSecretPoll = client.get("$baseUrl/api/v1/pairing/status/$requestId") {
                header(WebAdminServer.HEADER_PAIRING_SECRET, "wrong-secret")
            }
            assertEquals(HttpStatusCode.NotFound, wrongSecretPoll.status)

            // Poll with right secret returns pending
            val pendingPoll = json.parseToJsonElement(
                client.get("$baseUrl/api/v1/pairing/status/$requestId") {
                    header(WebAdminServer.HEADER_PAIRING_SECRET, pollSecret)
                }.bodyAsText(),
            ).jsonObject
            assertEquals("pending", pendingPoll["status"]!!.jsonPrimitive.content)

            // TV approves request
            val approvedSession = pairingRegistry.approveRequest(requestId)
            assertNotNull(approvedSession)

            // Browser A polls approved token
            val approvedPoll = json.parseToJsonElement(
                client.get("$baseUrl/api/v1/pairing/status/$requestId") {
                    header(WebAdminServer.HEADER_PAIRING_SECRET, pollSecret)
                }.bodyAsText(),
            ).jsonObject
            assertEquals("approved", approvedPoll["status"]!!.jsonPrimitive.content)
            val tokenA = approvedPoll["pairing_token"]!!.jsonPrimitive.content
            assertTrue(tokenA.isNotBlank())

            // Bootstrap with Browser A's token shows pairing_authorized = true & session info
            val bootA = json.parseToJsonElement(
                client.get("$baseUrl/api/v1/bootstrap") {
                    header(WebAdminServer.HEADER_PAIRING_TOKEN, tokenA)
                }.bodyAsText(),
            ).jsonObject
            assertTrue(bootA["pairing_authorized"]!!.jsonPrimitive.boolean)
            assertEquals("Browser A", bootA["pairing_session"]!!.jsonObject["client_label"]!!.jsonPrimitive.content)

            // Browser A can mutate config; Browser B (without token) STILL gets 403!
            val patchA = client.patch("$baseUrl/api/v1/config") {
                header(WebAdminServer.HEADER_PAIRING_TOKEN, tokenA)
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"Authorized Room"}}""")
            }
            assertEquals(HttpStatusCode.OK, patchA.status)

            val patchB = client.patch("$baseUrl/api/v1/config") {
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"Browser B Hijack"}}""")
            }
            assertEquals(HttpStatusCode.Forbidden, patchB.status)

            // Active sessions endpoint lists Browser A
            val sessionsJson = json.parseToJsonElement(client.get("$baseUrl/api/v1/pairing/sessions").bodyAsText()).jsonObject
            assertEquals(1, sessionsJson["sessions"]!!.jsonArray.size)

            // Browser A opens WS with AUTH pairing_token -> preview succeeds -> revoking session clears preview & closes WS
            var wsClosedOnRevoke = false
            client.webSocket(wsUrl) {
                withTimeout(5_000) { incoming.receive() as Frame.Text } // initial snapshot
                send(Frame.Text("""{"type":"AUTH","pairing_token":"$tokenA"}"""))
                val authedSnap = json.parseToJsonElement((withTimeout(5_000) { incoming.receive() as Frame.Text }).readText()).jsonObject
                assertTrue(authedSnap["pairing_authorized"]!!.jsonPrimitive.boolean)

                send(Frame.Text("""{"type":"PREVIEW_BRAND_STYLE","logo_height_dp":132}"""))
                val previewBroadcast = withTimeout(5_000) { incoming.receive() as Frame.Text }
                assertTrue(previewBroadcast.readText().contains("PREVIEW_BRAND_STYLE"))
                assertEquals(132, server.liveBrandPreview.value?.logoHeightDp)

                // Revoke Browser A via REST DELETE
                val delRes = client.delete("$baseUrl/api/v1/pairing/sessions/${approvedSession!!.sessionId}") {
                    header(WebAdminServer.HEADER_PAIRING_TOKEN, tokenA)
                }
                assertEquals(HttpStatusCode.OK, delRes.status)

                // Server clears preview immediately and notifies/closes WS
                delay(50)
                assertNull(server.liveBrandPreview.value)
                var closed = false
                for (attempt in 0 until 4) {
                    val next = withTimeout(5_000) { incoming.receiveCatching() }
                    if (next.isClosed || next.getOrNull() is Frame.Close) {
                        closed = true
                        break
                    }
                }
                wsClosedOnRevoke = closed
            }
            assertTrue(wsClosedOnRevoke)

            // Revoked token A is now rejected with 403
            val afterRevokePatch = client.patch("$baseUrl/api/v1/config") {
                header(WebAdminServer.HEADER_PAIRING_TOKEN, tokenA)
                contentType(ContentType.Application.Json)
                setBody("""{"room":{"room_name":"Should Fail"}}""")
            }
            assertEquals(HttpStatusCode.Forbidden, afterRevokePatch.status)
        }
    }

    @Test
    fun `returns structured stage and error_code from system apk endpoint for version and signer prechecks`(@TempDir tempDir: Path) {
        val certGood = "RELEASE-SIGNER-CERT-GOOD".toByteArray(StandardCharsets.UTF_8)
        val certEvil = "DIFFERENT-SIGNER-CERT-EVIL".toByteArray(StandardCharsets.UTF_8)
        val expectedSha = sha256Hex(certGood)
        val installedApks = mutableListOf<Path>()

        val validator = ApkUpdateValidator(
            expectedPackageName = "com.quickscreen.tv",
            installedVersionCode = 100L,
            allowSameVersion = false,
            expectedSignerCertSha256 = setOf(expectedSha),
        )

        withRunningServer(tempDir, apkUpdateValidator = validator, onApkInstalled = { installedApks.add(it) }) { baseUrl, _, _, _, client, _ ->
            suspend fun uploadApk(bytes: ByteArray, fileName: String) = client.post("$baseUrl/api/v1/system/apk") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                bytes,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "application/vnd.android.package-archive")
                                    append(HttpHeaders.ContentDisposition, "filename=\"$fileName\"")
                                },
                            )
                        },
                    ),
                )
            }

            // Downgrade (99 < 100)
            val downRes = uploadApk(buildSyntheticApkWithCert("com.quickscreen.tv", 99, certGood), "down.apk")
            assertEquals(HttpStatusCode.BadRequest, downRes.status)
            val downJson = json.parseToJsonElement(downRes.bodyAsText()).jsonObject
            assertEquals("precheck_failed", downJson["stage"]!!.jsonPrimitive.content)
            assertEquals("VERSION_DOWNGRADE", downJson["error_code"]!!.jsonPrimitive.content)

            // Same version (100 == 100)
            val sameRes = uploadApk(buildSyntheticApkWithCert("com.quickscreen.tv", 100, certGood), "same.apk")
            assertEquals(HttpStatusCode.BadRequest, sameRes.status)
            val sameJson = json.parseToJsonElement(sameRes.bodyAsText()).jsonObject
            assertEquals("precheck_failed", sameJson["stage"]!!.jsonPrimitive.content)
            assertEquals("VERSION_SAME", sameJson["error_code"]!!.jsonPrimitive.content)

            // Different signer (105 > 100, wrong cert)
            val sigRes = uploadApk(buildSyntheticApkWithCert("com.quickscreen.tv", 105, certEvil), "evil.apk")
            assertEquals(HttpStatusCode.BadRequest, sigRes.status)
            val sigJson = json.parseToJsonElement(sigRes.bodyAsText()).jsonObject
            assertEquals("precheck_failed", sigJson["stage"]!!.jsonPrimitive.content)
            assertEquals("SIGNATURE_MISMATCH", sigJson["error_code"]!!.jsonPrimitive.content)
            assertTrue(installedApks.isEmpty())

            // Valid higher version + matching signer -> 200 awaiting_tv_confirm
            val okRes = uploadApk(buildSyntheticApkWithCert("com.quickscreen.tv", 101, certGood), "ok.apk")
            assertEquals(HttpStatusCode.OK, okRes.status)
            val okJson = json.parseToJsonElement(okRes.bodyAsText()).jsonObject
            assertTrue(okJson["accepted"]!!.jsonPrimitive.boolean)
            assertEquals("awaiting_tv_confirm", okJson["stage"]!!.jsonPrimitive.content)
            assertEquals(101, okJson["version_code"]!!.jsonPrimitive.int)
            assertEquals(1, installedApks.size)
        }
    }

    @Test
    fun consecutiveLogoUploadsProduceDistinctPathsEmitConfigFlowAndCleanupOldLogoFiles(@TempDir tempDir: Path) {
        val mediaDir = tempDir.resolve("media")
        Files.createDirectories(mediaDir)
        Files.write(mediaDir.resolve("logo.png"), byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47))
        val configRepo = QuickScreenConfigRepository(tempDir.resolve("config.json")).also { it.loadOrCreate() }

        withRunningServer(tempDir, configRepository = configRepo) { baseUrl, _, _, _, client, _ ->
            val png1 = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3)
            val upload1 = client.post("$baseUrl/api/v1/media/logo") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                png1,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "image/png")
                                    append(HttpHeaders.ContentDisposition, "filename=\"brand-old.png\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, upload1.status)
            val logoFile1 = json.parseToJsonElement(upload1.bodyAsText())
                .jsonObject["config"]!!.jsonObject["brand"]!!.jsonObject["logo_file"]!!.jsonPrimitive.content
            assertTrue(logoFile1.startsWith("media/logo-"), "Expected unique logo path, got: $logoFile1")
            assertTrue(logoFile1.endsWith(".png"), "Expected .png suffix, got: $logoFile1")
            assertEquals(logoFile1, configRepo.configFlow.value.brand.logoFile)
            assertArrayEquals(png1, client.get("$baseUrl/$logoFile1").bodyAsBytes())
            assertFalse(Files.exists(mediaDir.resolve("logo.png")), "Legacy logo.png should be cleaned up")

            val png2 = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 4, 5, 6, 7)
            val upload2 = client.post("$baseUrl/api/v1/media/logo") {
                setBody(
                    MultiPartFormDataContent(
                        formData {
                            append(
                                "file",
                                png2,
                                Headers.build {
                                    append(HttpHeaders.ContentType, "image/png")
                                    append(HttpHeaders.ContentDisposition, "filename=\"brand-new.png\"")
                                },
                            )
                        },
                    ),
                )
            }
            assertEquals(HttpStatusCode.OK, upload2.status)
            val logoFile2 = json.parseToJsonElement(upload2.bodyAsText())
                .jsonObject["config"]!!.jsonObject["brand"]!!.jsonObject["logo_file"]!!.jsonPrimitive.content
            assertTrue(logoFile2.startsWith("media/logo-"), "Expected unique logo path, got: $logoFile2")
            assertTrue(logoFile2.endsWith(".png"), "Expected .png suffix, got: $logoFile2")
            assertNotEquals(logoFile1, logoFile2)
            assertEquals(logoFile2, configRepo.configFlow.value.brand.logoFile)
            assertArrayEquals(png2, client.get("$baseUrl/$logoFile2").bodyAsBytes())
            assertFalse(
                Files.exists(mediaDir.resolve(logoFile1.removePrefix("media/"))),
                "Previous versioned logo file should be cleaned up",
            )
        }
    }

    @Test
    fun `bootstrap exposes max_res matching coordinator maxResolution including live updates`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, coordinator, client, _ ->
            val bootInitial = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertEquals(coordinator.maxResolution(), bootInitial["max_res"]!!.jsonPrimitive.content)

            coordinator.updateMaxResolution(1920, 1080, 60)
            val boot1080p = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertEquals("1920x1080@60", boot1080p["max_res"]!!.jsonPrimitive.content)

            coordinator.updateMaxResolution(3840, 2160, 30)
            val boot4k30 = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertEquals("3840x2160@30", boot4k30["max_res"]!!.jsonPrimitive.content)
        }
    }

    @Test
    fun `bootstrap exposes per-codec codec_caps alongside max_res`(@TempDir tempDir: Path) {
        withRunningServer(tempDir) { baseUrl, _, _, coordinator, client, _ ->
            coordinator.updateMaxResolution(1920, 1080, 60)
            coordinator.updateCodecCapabilities("h265:1920x1080@60,h264:3840x2160@60")

            val bootRes = client.get("$baseUrl/api/v1/bootstrap")
            assertEquals(HttpStatusCode.OK, bootRes.status)
            val boot = json.parseToJsonElement(bootRes.bodyAsText()).jsonObject
            assertEquals("1920x1080@60", boot["max_res"]!!.jsonPrimitive.content)
            assertEquals("h265:1920x1080@60,h264:3840x2160@60", boot["codec_caps"]!!.jsonPrimitive.content)
            assertEquals(
                listOf("h265", "h264"),
                boot["supported_codecs"]!!.jsonArray.map { it.jsonPrimitive.content },
            )

            // Updating coordinator supported codecs reflects immediately in /api/v1/bootstrap
            coordinator.updateSupportedCodecs(listOf("h264"))
            val avcBoot = json.parseToJsonElement(client.get("$baseUrl/api/v1/bootstrap").bodyAsText()).jsonObject
            assertEquals(
                listOf("h264"),
                avcBoot["supported_codecs"]!!.jsonArray.map { it.jsonPrimitive.content },
            )
        }
    }

    private fun buildSyntheticApkWithCert(packageName: String, versionCode: Int, certDer: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zos ->
            zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
            zos.write(buildMinimalBinaryAxml(packageName, versionCode))
            zos.closeEntry()
            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write("dex\n035\u0000".toByteArray(StandardCharsets.US_ASCII))
            zos.closeEntry()
        }
        fun lp(bytes: ByteArray): ByteArray = ByteBuffer.allocate(4 + bytes.size)
            .order(ByteOrder.LITTLE_ENDIAN)
            .putInt(bytes.size)
            .put(bytes)
            .array()

        val signedData = ByteArrayOutputStream().apply {
            write(lp(ByteArray(0)))
            write(lp(lp(certDer)))
            write(lp(ByteArray(0)))
        }.toByteArray()
        val signer = ByteArrayOutputStream().apply {
            write(lp(signedData))
            write(lp(ByteArray(0)))
            write(lp(ByteArray(0)))
        }.toByteArray()
        val payload = lp(lp(signer))
        return injectApkSigningBlockV2(out.toByteArray(), payload)
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { String.format(Locale.ROOT, "%02x", it.toInt() and 0xFF) }
    }

    private fun buildSyntheticApk(packageName: String, versionCode: Int = 2): ByteArray {
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zos ->
            zos.putNextEntry(ZipEntry("AndroidManifest.xml"))
            zos.write(buildMinimalBinaryAxml(packageName, versionCode))
            zos.closeEntry()
            zos.putNextEntry(ZipEntry("classes.dex"))
            zos.write("dex\n035\u0000".toByteArray(StandardCharsets.US_ASCII))
            zos.closeEntry()
        }
        return injectApkSigningBlockV2(out.toByteArray())
    }

    private fun buildMinimalBinaryAxml(packageName: String, versionCode: Int = 2): ByteArray {
        val strings = listOf(
            "http://schemas.android.com/apk/res/android",
            "versionCode",
            "manifest",
            "package",
            packageName,
        )
        val poolPayload = ByteArrayOutputStream()
        val offsets = IntArray(strings.size)
        for ((idx, s) in strings.withIndex()) {
            offsets[idx] = poolPayload.size()
            val utf8 = s.toByteArray(StandardCharsets.UTF_8)
            poolPayload.write(s.length)
            poolPayload.write(utf8.size)
            poolPayload.write(utf8)
            poolPayload.write(0)
        }
        while (poolPayload.size() % 4 != 0) poolPayload.write(0)
        val stringData = poolPayload.toByteArray()
        val headerSize = 28
        val stringsStart = headerSize + strings.size * 4
        val poolChunkSize = stringsStart + stringData.size
        val resMapIds = intArrayOf(0, 0x0101021b)
        val resMapChunkSize = 8 + resMapIds.size * 4
        val startElemChunkSize = 16 + 20 + 2 * 20
        val totalSize = 8 + poolChunkSize + resMapChunkSize + startElemChunkSize

        val buf = ByteBuffer.allocate(totalSize).order(ByteOrder.LITTLE_ENDIAN)
        buf.putShort(0x0003)
        buf.putShort(0x0008)
        buf.putInt(totalSize)
        buf.putShort(0x0001)
        buf.putShort(headerSize.toShort())
        buf.putInt(poolChunkSize)
        buf.putInt(strings.size)
        buf.putInt(0)
        buf.putInt(1 shl 8)
        buf.putInt(stringsStart)
        buf.putInt(0)
        for (off in offsets) buf.putInt(off)
        buf.put(stringData)

        buf.putShort(0x0180)
        buf.putShort(0x0008)
        buf.putInt(resMapChunkSize)
        for (id in resMapIds) buf.putInt(id)

        buf.putShort(0x0102)
        buf.putShort(16)
        buf.putInt(startElemChunkSize)
        buf.putInt(1)
        buf.putInt(-1)
        buf.putInt(-1)
        buf.putInt(2) // manifest
        buf.putShort(20)
        buf.putShort(20)
        buf.putShort(2)
        buf.putShort(0)
        buf.putShort(0)
        buf.putShort(0)
        // package
        buf.putInt(-1)
        buf.putInt(3)
        buf.putInt(4)
        buf.putShort(8)
        buf.put(0)
        buf.put(0x03)
        buf.putInt(4)
        // versionCode
        buf.putInt(0)
        buf.putInt(1)
        buf.putInt(-1)
        buf.putShort(8)
        buf.put(0)
        buf.put(0x10)
        buf.putInt(versionCode)
        return buf.array()
    }

    private fun injectApkSigningBlockV2(zipBytes: ByteArray, v2Payload: ByteArray = byteArrayOf(1, 2, 3, 4)): ByteArray {
        var eocdOffset = -1
        for (i in zipBytes.size - 22 downTo maxOf(0, zipBytes.size - 65557)) {
            if (
                zipBytes[i] == 0x50.toByte() &&
                zipBytes[i + 1] == 0x4B.toByte() &&
                zipBytes[i + 2] == 0x05.toByte() &&
                zipBytes[i + 3] == 0x06.toByte()
            ) {
                eocdOffset = i
                break
            }
        }
        val cdOffset = ByteBuffer.wrap(zipBytes).order(ByteOrder.LITTLE_ENDIAN).getInt(eocdOffset + 16)
        val pairLen = 4L + v2Payload.size
        val sizeOfBlock = (8 + 4 + v2Payload.size + 8 + 16).toLong()
        val totalBlockSize = 8 + sizeOfBlock.toInt()
        val sig = ByteBuffer.allocate(totalBlockSize).order(ByteOrder.LITTLE_ENDIAN)
        sig.putLong(sizeOfBlock)
        sig.putLong(pairLen)
        sig.putInt(0x7109871a)
        sig.put(v2Payload)
        sig.putLong(sizeOfBlock)
        sig.put("APK Sig Block 42".toByteArray(StandardCharsets.US_ASCII))

        val out = ByteArray(zipBytes.size + totalBlockSize)
        System.arraycopy(zipBytes, 0, out, 0, cdOffset)
        System.arraycopy(sig.array(), 0, out, cdOffset, totalBlockSize)
        System.arraycopy(zipBytes, cdOffset, out, cdOffset + totalBlockSize, zipBytes.size - cdOffset)
        ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN).putInt(eocdOffset + totalBlockSize + 16, cdOffset + totalBlockSize)
        return out
    }
}
