package com.quickscreen.tv.config

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.nio.file.Files
import java.nio.file.Path

class QuickScreenConfigRepositoryTest {

    @Test
    fun `serializes full JSON Schema v1 with exact spec snake_case keys and defaults`(@TempDir tempDir: Path) {
        val repo = QuickScreenConfigRepository(tempDir.resolve("config.json"))
        val loaded = repo.loadOrCreate()

        assertEquals(1, loaded.schemaVersion)
        assertTrue(loaded.deviceId.startsWith("qs-"))
        assertEquals(56, loaded.brand.logoHeightDp)
        assertEquals(32, loaded.brand.titleFontSizeSp)
        assertEquals(22, loaded.room.roomFontSizeSp)
        assertEquals(54, loaded.display.timeFontSizeSp)
        assertEquals(16, loaded.display.dateFontSizeSp)
        assertEquals("left", loaded.display.infoAlign)
        assertEquals("immersive", loaded.display.layout)
        assertEquals("dark", loaded.display.cardTheme)
        assertEquals(38, loaded.display.panelWidthPct)
        assertEquals(32, loaded.display.panelMarginTopDp)
        assertEquals(32, loaded.display.panelMarginBottomDp)
        assertEquals(24, loaded.display.panelMarginLeftDp)
        assertEquals(32, loaded.display.panelMarginRightDp)
        assertEquals(78, loaded.display.panelBgOpacityPct)
        assertEquals(30, loaded.display.qrSizeDp)
        assertTrue(loaded.display.qrShowText)
        assertTrue(loaded.wallpapers.dynamicMotion)
        assertTrue(loaded.wallpapers.uhdDecode)
        assertEquals("last_wins", loaded.security.preemptionPolicy)
        assertEquals(9980, loaded.system.webPort)
        assertEquals(9870, loaded.system.controlPort)

        val rawJson = Files.readString(tempDir.resolve("config.json"))
        val root = Json.parseToJsonElement(rawJson).jsonObject
        assertEquals(1, root["schema_version"]!!.jsonPrimitive.int)
        assertEquals(56, root["brand"]!!.jsonObject["logo_height_dp"]!!.jsonPrimitive.int)
        assertEquals(32, root["brand"]!!.jsonObject["title_font_size_sp"]!!.jsonPrimitive.int)
        assertEquals(22, root["room"]!!.jsonObject["room_font_size_sp"]!!.jsonPrimitive.int)
        assertEquals(54, root["display"]!!.jsonObject["time_font_size_sp"]!!.jsonPrimitive.int)
        assertEquals(16, root["display"]!!.jsonObject["date_font_size_sp"]!!.jsonPrimitive.int)
        assertEquals("left", root["display"]!!.jsonObject["info_align"]!!.jsonPrimitive.content)
        assertEquals("immersive", root["display"]!!.jsonObject["layout"]!!.jsonPrimitive.content)
        assertEquals("dark", root["display"]!!.jsonObject["card_theme"]!!.jsonPrimitive.content)
        assertEquals(38, root["display"]!!.jsonObject["panel_width_pct"]!!.jsonPrimitive.int)
        assertEquals(32, root["display"]!!.jsonObject["panel_margin_top_dp"]!!.jsonPrimitive.int)
        assertEquals(32, root["display"]!!.jsonObject["panel_margin_bottom_dp"]!!.jsonPrimitive.int)
        assertEquals(24, root["display"]!!.jsonObject["panel_margin_left_dp"]!!.jsonPrimitive.int)
        assertEquals(32, root["display"]!!.jsonObject["panel_margin_right_dp"]!!.jsonPrimitive.int)
        assertEquals(78, root["display"]!!.jsonObject["panel_bg_opacity_pct"]!!.jsonPrimitive.int)
        assertEquals(30, root["display"]!!.jsonObject["qr_size_dp"]!!.jsonPrimitive.int)
        assertTrue(root["display"]!!.jsonObject["qr_show_text"]!!.jsonPrimitive.boolean)
        assertTrue(root["wallpapers"]!!.jsonObject["dynamic_motion"]!!.jsonPrimitive.boolean)
        assertTrue(root["wallpapers"]!!.jsonObject["uhd_decode"]!!.jsonPrimitive.boolean)
    }

    @Test
    fun `clamps out-of-range style values and normalizes invalid enums`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("config.json")
        Files.writeString(
            configPath,
            """
            {
              "schema_version": 1,
              "device_id": "qs-8f4a21c9",
              "brand": {
                "logo_visible": true,
                "logo_file": "media/logo.png",
                "logo_height_dp": 999,
                "company_name": "Acme Corp",
                "title_font_size_sp": 4
              },
              "room": {
                "room_name": "302 观澜会议室",
                "room_font_size_sp": 200,
                "custom_broadcast_name": null
              },
              "display": {
                "layout": "unsupported_layout",
                "card_theme": "neon",
                "info_align": "right",
                "clock_24h": false,
                "time_font_size_sp": 10,
                "show_date": true,
                "date_font_size_sp": 120,
                "show_wifi_hint": true,
                "wifi_ssid": "Office-5G",
                "wifi_password": "",
                "show_quick_code": true,
                "welcome_notice": "Welcome"
              },
              "wallpapers": {
                "fit_mode": "stretch",
                "interval_sec": 999,
                "items": []
              },
              "security": {
                "admin_password_hash": null,
                "hide_standby_qr": false,
                "cast_pin_enabled": true,
                "cast_pin_mode": "invalid",
                "cast_pin_static": "1234",
                "preemption_policy": "chaos"
              },
              "system": {
                "auto_start_on_boot": true,
                "keep_screen_on": true,
                "oled_pixel_shift": true,
                "web_port": 9980,
                "control_port": 9870
              }
            }
            """.trimIndent(),
        )

        val repo = QuickScreenConfigRepository(configPath)
        val cfg = repo.loadOrCreate()

        assertEquals(160, cfg.brand.logoHeightDp)
        assertEquals(18, cfg.brand.titleFontSizeSp)
        assertEquals(48, cfg.room.roomFontSizeSp)
        assertEquals(32, cfg.display.timeFontSizeSp)
        assertEquals(32, cfg.display.dateFontSizeSp)
        assertEquals("immersive", cfg.display.layout)
        assertEquals("dark", cfg.display.cardTheme)
        assertEquals("left", cfg.display.infoAlign)
        assertEquals("cover", cfg.wallpapers.fitMode)
        assertEquals(300, cfg.wallpapers.intervalSec)
        assertEquals("dynamic", cfg.security.castPinMode)
        assertEquals("last_wins", cfg.security.preemptionPolicy)

        // Verify lower bounds and interval_sec == 0 (fixed wallpaper) preservation
        val updated = repo.update { current ->
            current.copy(
                brand = current.brand.copy(logoHeightDp = 5, titleFontSizeSp = 100),
                room = current.room.copy(roomFontSizeSp = 2),
                display = current.display.copy(
                    layout = "immersive",
                    cardTheme = "auto",
                    infoAlign = "center",
                    timeFontSizeSp = 150,
                    dateFontSizeSp = 1,
                ),
                wallpapers = current.wallpapers.copy(intervalSec = 0),
                security = current.security.copy(preemptionPolicy = "first_locked"),
            )
        }
        assertEquals(24, updated.brand.logoHeightDp)
        assertEquals(64, updated.brand.titleFontSizeSp)
        assertEquals(16, updated.room.roomFontSizeSp)
        assertEquals(96, updated.display.timeFontSizeSp)
        assertEquals(12, updated.display.dateFontSizeSp)
        assertEquals("immersive", updated.display.layout)
        assertEquals("auto", updated.display.cardTheme)
        assertEquals("center", updated.display.infoAlign)
        assertEquals(0, updated.wallpapers.intervalSec)
        assertEquals("first_locked", updated.security.preemptionPolicy)
    }

    @Test
    fun `writes atomically without temp file residue and resolves broadcast name`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("config.json")
        val repo = QuickScreenConfigRepository(configPath)
        val initial = repo.loadOrCreate()

        assertEquals(initial.room.roomName, initial.resolvedBroadcastName())

        val withRoom = repo.update {
            it.copy(room = it.room.copy(roomName = "302 观澜会议室", customBroadcastName = "   "))
        }
        assertEquals("302 观澜会议室", withRoom.resolvedBroadcastName())

        val withOverride = repo.update {
            it.copy(room = it.room.copy(customBroadcastName = "Boardroom-302"))
        }
        assertEquals("Boardroom-302", withOverride.resolvedBroadcastName())

        assertTrue(Files.exists(configPath))
        assertFalse(Files.exists(tempDir.resolve("config.json.tmp")))

        val reloaded = QuickScreenConfigRepository(configPath).loadOrCreate()
        assertEquals(initial.deviceId, reloaded.deviceId)
        assertEquals("Boardroom-302", reloaded.resolvedBroadcastName())
    }

    @Test
    fun `recovers cleanly when config file is corrupted`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("config.json")
        Files.writeString(configPath, "{not valid json!!!")

        val repo = QuickScreenConfigRepository(configPath)
        val recovered = repo.loadOrCreate()
        assertEquals(1, recovered.schemaVersion)
        assertEquals(56, recovered.brand.logoHeightDp)
        assertTrue(repo.isWriteProtected)
        assertFalse(repo.recoveredFromCorruption)
        assertNotNull(repo.recoveryWarning)
        // Corrupt file must NOT be silently wiped to passwordless default on disk
        assertEquals("{not valid json!!!", Files.readString(configPath))
        assertThrows(ConfigWriteProtectedException::class.java) {
            repo.update { it.copy(room = it.room.copy(roomName = "Blocked")) }
        }
    }

    @Test
    fun `writes config bak on valid save and recovers deviceId and adminPasswordHash from truncated json`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("config.json")
        val bakPath = tempDir.resolve("config.json.bak")
        val repo1 = QuickScreenConfigRepository(configPath)
        val initial = repo1.loadOrCreate()
        val saved = repo1.update {
            it.copy(
                room = it.room.copy(roomName = "302 观澜会议室"),
                security = it.security.copy(
                    adminPasswordHash = "pbkdf2_sha256\$65536\$salt\$hash",
                    castPinEnabled = true,
                    castPinMode = "static",
                    castPinStatic = "7391",
                ),
            )
        }
        assertTrue(Files.isRegularFile(bakPath))

        // Simulate crash truncation of primary config.json
        val raw = Files.readString(configPath)
        Files.writeString(configPath, raw.substring(0, raw.length / 3))

        val repo2 = QuickScreenConfigRepository(configPath)
        val recovered = repo2.loadOrCreate()
        assertTrue(repo2.recoveredFromCorruption)
        assertFalse(repo2.isWriteProtected)
        assertNotNull(repo2.recoveryWarning)
        assertEquals(initial.deviceId, recovered.deviceId)
        assertEquals("pbkdf2_sha256\$65536\$salt\$hash", recovered.security.adminPasswordHash)
        assertEquals("302 观澜会议室", recovered.room.roomName)
        assertEquals("7391", recovered.security.castPinStatic)
        assertEquals(saved.deviceId, recovered.deviceId)

        // Subsequent normal reload sees clean config without recovery warning
        val repo3 = QuickScreenConfigRepository(configPath)
        val clean = repo3.loadOrCreate()
        assertFalse(repo3.recoveredFromCorruption)
        assertNull(repo3.recoveryWarning)
        assertEquals(initial.deviceId, clean.deviceId)
    }

    @Test
    fun `rejects non-4-digit static PIN instead of silently zero-padding`() {
        assertTrue(SecurityConfig.isValidStaticPin("0042"))
        assertFalse(SecurityConfig.isValidStaticPin("12"))
        assertFalse(SecurityConfig.isValidStaticPin("12a4"))
        assertFalse(SecurityConfig.isValidStaticPin("12345"))
        assertFalse(SecurityConfig.isValidStaticPin(""))

        assertThrows(IllegalArgumentException::class.java) {
            SecurityConfig.requireValidStaticPin("12")
        }
        assertThrows(IllegalArgumentException::class.java) {
            SecurityConfig.requireValidStaticPin("abcd")
        }

        // Clamping a corrupted PIN does NOT zero-pad "12" into "0012"; falls back to default "4829"
        val bad = SecurityConfig(castPinStatic = "12").clamped()
        assertEquals("4829", bad.castPinStatic)
    }

    @Test
    fun `clamps panel layout and opacity bounds and deserializes legacy config without panel keys`(@TempDir tempDir: Path) {
        // Legacy config JSON lacking the 6 panel_* fields must deserialize with defaults
        val legacyPath = tempDir.resolve("legacy-config.json")
        Files.writeString(
            legacyPath,
            """
            {
              "schema_version": 1,
              "device_id": "qs-legacy01",
              "display": {
                "layout": "immersive",
                "card_theme": "light",
                "info_align": "center"
              }
            }
            """.trimIndent(),
        )
        val legacyLoaded = QuickScreenConfigRepository(legacyPath).loadOrCreate()
        assertEquals("immersive", legacyLoaded.display.layout)
        assertEquals(38, legacyLoaded.display.panelWidthPct)
        assertEquals(32, legacyLoaded.display.panelMarginTopDp)
        assertEquals(32, legacyLoaded.display.panelMarginBottomDp)
        assertEquals(24, legacyLoaded.display.panelMarginLeftDp)
        assertEquals(32, legacyLoaded.display.panelMarginRightDp)
        assertEquals(78, legacyLoaded.display.panelBgOpacityPct)

        // Upper-bound clamping
        val tooHigh = DisplayConfig(
            panelWidthPct = 90,
            panelMarginTopDp = 200,
            panelMarginBottomDp = 150,
            panelMarginLeftDp = 120,
            panelMarginRightDp = 999,
            panelBgOpacityPct = 140,
        ).clamped()
        assertEquals(58, tooHigh.panelWidthPct)
        assertEquals(96, tooHigh.panelMarginTopDp)
        assertEquals(96, tooHigh.panelMarginBottomDp)
        assertEquals(96, tooHigh.panelMarginLeftDp)
        assertEquals(96, tooHigh.panelMarginRightDp)
        assertEquals(100, tooHigh.panelBgOpacityPct)

        // Lower-bound clamping
        val tooLow = DisplayConfig(
            panelWidthPct = 5,
            panelMarginTopDp = -10,
            panelMarginBottomDp = -1,
            panelMarginLeftDp = -50,
            panelMarginRightDp = -99,
            panelBgOpacityPct = -20,
        ).clamped()
        assertEquals(24, tooLow.panelWidthPct)
        assertEquals(0, tooLow.panelMarginTopDp)
        assertEquals(0, tooLow.panelMarginBottomDp)
        assertEquals(0, tooLow.panelMarginLeftDp)
        assertEquals(0, tooLow.panelMarginRightDp)
        assertEquals(0, tooLow.panelBgOpacityPct)
    }

    @Test
    fun `clamps qr_size_dp bounds and deserializes legacy config without qr keys`(@TempDir tempDir: Path) {
        val legacyPath = tempDir.resolve("legacy-qr-config.json")
        Files.writeString(
            legacyPath,
            """
            {
              "schema_version": 1,
              "device_id": "qs-legacyqr",
              "display": {
                "layout": "split",
                "card_theme": "dark"
              }
            }
            """.trimIndent(),
        )
        val legacyLoaded = QuickScreenConfigRepository(legacyPath).loadOrCreate()
        assertEquals(ConfigBounds.QR_SIZE_DP_DEFAULT, legacyLoaded.display.qrSizeDp)
        assertEquals(30, legacyLoaded.display.qrSizeDp)
        assertTrue(legacyLoaded.display.qrShowText)

        val tooHigh = DisplayConfig(qrSizeDp = 300, qrShowText = false).clamped()
        assertEquals(ConfigBounds.QR_SIZE_DP_MAX, tooHigh.qrSizeDp)
        assertEquals(180, tooHigh.qrSizeDp)
        assertFalse(tooHigh.qrShowText)

        val tooLow = DisplayConfig(qrSizeDp = 12, qrShowText = true).clamped()
        assertEquals(ConfigBounds.QR_SIZE_DP_MIN, tooLow.qrSizeDp)
        assertEquals(24, tooLow.qrSizeDp)
        assertTrue(tooLow.qrShowText)

        val minAllowed = DisplayConfig(qrSizeDp = 24, qrShowText = false).clamped()
        assertEquals(24, minAllowed.qrSizeDp)
        assertFalse(minAllowed.qrShowText)

        val inRange = DisplayConfig(qrSizeDp = 120, qrShowText = false).clamped()
        assertEquals(120, inRange.qrSizeDp)
        assertFalse(inRange.qrShowText)
    }

    @Test
    fun `defaults dynamic_motion to true for legacy config and persists false cleanly`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("legacy-wallpaper-motion.json")
        Files.writeString(
            configPath,
            """
            {
              "schema_version": 1,
              "device_id": "qs-legacymotion",
              "wallpapers": {
                "fit_mode": "cover",
                "interval_sec": 15,
                "items": []
              }
            }
            """.trimIndent(),
        )

        val repo = QuickScreenConfigRepository(configPath)
        val legacyLoaded = repo.loadOrCreate()
        assertTrue(legacyLoaded.wallpapers.dynamicMotion)
        assertTrue(legacyLoaded.wallpapers.uhdDecode)

        val disabled = repo.update { cfg ->
            cfg.copy(wallpapers = cfg.wallpapers.copy(dynamicMotion = false, uhdDecode = false))
        }
        assertFalse(disabled.wallpapers.dynamicMotion)
        assertFalse(disabled.wallpapers.uhdDecode)

        val rawJson = Files.readString(configPath)
        val root = Json.parseToJsonElement(rawJson).jsonObject
        assertFalse(root["wallpapers"]!!.jsonObject["dynamic_motion"]!!.jsonPrimitive.boolean)
        assertFalse(root["wallpapers"]!!.jsonObject["uhd_decode"]!!.jsonPrimitive.boolean)

        val reloaded = QuickScreenConfigRepository(configPath).loadOrCreate()
        assertFalse(reloaded.wallpapers.dynamicMotion)
        assertFalse(reloaded.wallpapers.uhdDecode)
    }

    @Test
    fun `defaults show_diagnostics_hud to false and persists toggle cleanly`(@TempDir tempDir: Path) {
        val configPath = tempDir.resolve("legacy-hud.json")
        Files.writeString(
            configPath,
            """
            {
              "schema_version": 1,
              "device_id": "qs-legacyhud",
              "system": {
                "auto_start_on_boot": true,
                "keep_screen_on": true,
                "oled_pixel_shift": false
              }
            }
            """.trimIndent(),
        )

        val repo = QuickScreenConfigRepository(configPath)
        val loaded = repo.loadOrCreate()
        assertFalse(loaded.system.showDiagnosticsHud)

        val enabled = repo.update { cfg ->
            cfg.copy(system = cfg.system.copy(showDiagnosticsHud = true))
        }
        assertTrue(enabled.system.showDiagnosticsHud)

        val rawJson = Files.readString(configPath)
        val root = Json.parseToJsonElement(rawJson).jsonObject
        assertTrue(root["system"]!!.jsonObject["show_diagnostics_hud"]!!.jsonPrimitive.boolean)

        val reloaded = QuickScreenConfigRepository(configPath).loadOrCreate()
        assertTrue(reloaded.system.showDiagnosticsHud)
    }
}
