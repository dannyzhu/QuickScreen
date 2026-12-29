package com.quickscreen.tv.config

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.security.SecureRandom

object ConfigBounds {
    const val SCHEMA_VERSION = 1

    const val LOGO_HEIGHT_MIN = 24
    const val LOGO_HEIGHT_MAX = 160
    const val LOGO_HEIGHT_DEFAULT = 56

    const val TITLE_FONT_MIN = 18
    const val TITLE_FONT_MAX = 64
    const val TITLE_FONT_DEFAULT = 32

    const val ROOM_FONT_MIN = 16
    const val ROOM_FONT_MAX = 48
    const val ROOM_FONT_DEFAULT = 22

    const val TIME_FONT_MIN = 32
    const val TIME_FONT_MAX = 96
    const val TIME_FONT_DEFAULT = 54

    const val DATE_FONT_MIN = 12
    const val DATE_FONT_MAX = 32
    const val DATE_FONT_DEFAULT = 16

    const val INTERVAL_MIN = 5
    const val INTERVAL_MAX = 300
    const val INTERVAL_DEFAULT = 15

    const val PANEL_WIDTH_PCT_MIN = 24
    const val PANEL_WIDTH_PCT_MAX = 58
    const val PANEL_WIDTH_PCT_DEFAULT = 38

    const val PANEL_MARGIN_MIN = 0
    const val PANEL_MARGIN_MAX = 96
    const val PANEL_MARGIN_TOP_DEFAULT = 32
    const val PANEL_MARGIN_BOTTOM_DEFAULT = 32
    const val PANEL_MARGIN_LEFT_DEFAULT = 24
    const val PANEL_MARGIN_RIGHT_DEFAULT = 32

    const val PANEL_BG_OPACITY_MIN = 0
    const val PANEL_BG_OPACITY_MAX = 100
    const val PANEL_BG_OPACITY_DEFAULT = 78

    const val LOADING_SCALE_DEFAULT = 50
    val LOADING_SCALE_RANGE = 40..120
    const val QR_SIZE_DP_MIN = 24
    const val QR_SIZE_DP_MAX = 180
    const val QR_SIZE_DP_DEFAULT = 30

    val VALID_LAYOUTS = setOf("split", "immersive", "guide")
    val VALID_CARD_THEMES = setOf("dark", "light", "auto")
    val VALID_INFO_ALIGNS = setOf("left", "center")
    val VALID_FIT_MODES = setOf("cover", "contain")
    val VALID_PIN_MODES = setOf("dynamic", "static")
    val VALID_PREEMPTION_POLICIES = setOf("last_wins", "first_locked")
}

@Serializable
data class BrandConfig(
    @SerialName("logo_visible") val logoVisible: Boolean = true,
    @SerialName("logo_file") val logoFile: String? = null,
    @SerialName("logo_height_dp") val logoHeightDp: Int = ConfigBounds.LOGO_HEIGHT_DEFAULT,
    @SerialName("company_name") val companyName: String = "QuickScreen",
    @SerialName("title_font_size_sp") val titleFontSizeSp: Int = ConfigBounds.TITLE_FONT_DEFAULT,
) {
    fun clamped(): BrandConfig = copy(
        logoHeightDp = logoHeightDp.coerceIn(ConfigBounds.LOGO_HEIGHT_MIN, ConfigBounds.LOGO_HEIGHT_MAX),
        titleFontSizeSp = titleFontSizeSp.coerceIn(ConfigBounds.TITLE_FONT_MIN, ConfigBounds.TITLE_FONT_MAX),
        companyName = companyName.trim().take(120),
    )
}

@Serializable
data class RoomConfig(
    @SerialName("room_name") val roomName: String = "QuickScreen TV",
    @SerialName("room_font_size_sp") val roomFontSizeSp: Int = ConfigBounds.ROOM_FONT_DEFAULT,
    @SerialName("custom_broadcast_name") val customBroadcastName: String? = null,
) {
    fun clamped(): RoomConfig = copy(
        roomName = roomName.trim().ifEmpty { "QuickScreen TV" }.take(80),
        roomFontSizeSp = roomFontSizeSp.coerceIn(ConfigBounds.ROOM_FONT_MIN, ConfigBounds.ROOM_FONT_MAX),
        customBroadcastName = customBroadcastName?.trim()?.takeIf { it.isNotEmpty() }?.take(80),
    )
}

@Serializable
data class DisplayConfig(
    @SerialName("layout") val layout: String = "immersive",
    @SerialName("card_theme") val cardTheme: String = "dark",
    @SerialName("info_align") val infoAlign: String = "left",
    @SerialName("clock_24h") val clock24h: Boolean = true,
    @SerialName("time_font_size_sp") val timeFontSizeSp: Int = ConfigBounds.TIME_FONT_DEFAULT,
    @SerialName("show_date") val showDate: Boolean = true,
    @SerialName("date_font_size_sp") val dateFontSizeSp: Int = ConfigBounds.DATE_FONT_DEFAULT,
    @SerialName("show_wifi_hint") val showWifiHint: Boolean = true,
    @SerialName("wifi_ssid") val wifiSsid: String = "",
    @SerialName("wifi_password") val wifiPassword: String = "",
    @SerialName("show_quick_code") val showQuickCode: Boolean = true,
    @SerialName("welcome_notice") val welcomeNotice: String = "支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏",
    @SerialName("panel_width_pct") val panelWidthPct: Int = ConfigBounds.PANEL_WIDTH_PCT_DEFAULT,
    @SerialName("panel_margin_top_dp") val panelMarginTopDp: Int = ConfigBounds.PANEL_MARGIN_TOP_DEFAULT,
    @SerialName("panel_margin_bottom_dp") val panelMarginBottomDp: Int = ConfigBounds.PANEL_MARGIN_BOTTOM_DEFAULT,
    @SerialName("panel_margin_left_dp") val panelMarginLeftDp: Int = ConfigBounds.PANEL_MARGIN_LEFT_DEFAULT,
    @SerialName("panel_margin_right_dp") val panelMarginRightDp: Int = ConfigBounds.PANEL_MARGIN_RIGHT_DEFAULT,
    @SerialName("panel_bg_opacity_pct") val panelBgOpacityPct: Int = ConfigBounds.PANEL_BG_OPACITY_DEFAULT,
    @SerialName("loading_scale_pct") val loadingScalePct: Int = ConfigBounds.LOADING_SCALE_DEFAULT,
    @SerialName("qr_size_dp") val qrSizeDp: Int = ConfigBounds.QR_SIZE_DP_DEFAULT,
    @SerialName("qr_show_text") val qrShowText: Boolean = true,
) {
    fun clamped(): DisplayConfig = copy(
        layout = if (layout in ConfigBounds.VALID_LAYOUTS) layout else "immersive",
        cardTheme = if (cardTheme in ConfigBounds.VALID_CARD_THEMES) cardTheme else "dark",
        infoAlign = if (infoAlign in ConfigBounds.VALID_INFO_ALIGNS) infoAlign else "left",
        timeFontSizeSp = timeFontSizeSp.coerceIn(ConfigBounds.TIME_FONT_MIN, ConfigBounds.TIME_FONT_MAX),
        dateFontSizeSp = dateFontSizeSp.coerceIn(ConfigBounds.DATE_FONT_MIN, ConfigBounds.DATE_FONT_MAX),
        wifiSsid = wifiSsid.take(64),
        wifiPassword = wifiPassword.take(64),
        welcomeNotice = welcomeNotice.take(240),
        panelWidthPct = panelWidthPct.coerceIn(ConfigBounds.PANEL_WIDTH_PCT_MIN, ConfigBounds.PANEL_WIDTH_PCT_MAX),
        panelMarginTopDp = panelMarginTopDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginBottomDp = panelMarginBottomDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginLeftDp = panelMarginLeftDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginRightDp = panelMarginRightDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelBgOpacityPct = panelBgOpacityPct.coerceIn(ConfigBounds.PANEL_BG_OPACITY_MIN, ConfigBounds.PANEL_BG_OPACITY_MAX),
        loadingScalePct = loadingScalePct.coerceIn(ConfigBounds.LOADING_SCALE_RANGE),
        qrSizeDp = qrSizeDp.coerceIn(ConfigBounds.QR_SIZE_DP_MIN, ConfigBounds.QR_SIZE_DP_MAX),
    )
}

@Serializable
data class WallpaperItem(
    @SerialName("id") val id: String,
    @SerialName("file") val file: String,
    @SerialName("label") val label: String = "",
    @SerialName("hdr_headroom") val hdrHeadroom: Float = 1f,
)

// Only generated HEIC renditions have companions. Never derive paths from uploaded names.
fun wallpaperCompanions(name: String): List<String> {
    if (!Regex("""wp-[0-9a-f]{10}\.(hdr|heic)\.jpg""").matches(name)) return emptyList()
    val id = name.substringBefore('.')
    return if (name.endsWith(".hdr.jpg")) listOf("$id.heic", "$id.gain") else listOf("$id.heic")
}

@Serializable
data class WallpapersConfig(
    @SerialName("fit_mode") val fitMode: String = "cover",
    @SerialName("interval_sec") val intervalSec: Int = ConfigBounds.INTERVAL_DEFAULT,
    @SerialName("dynamic_motion") val dynamicMotion: Boolean = true,
    @SerialName("hdr_enabled") val hdrEnabled: Boolean = true,
    @SerialName("uhd_decode") val uhdDecode: Boolean = true,
    @SerialName("items") val items: List<WallpaperItem> = emptyList(),
) {
    fun clamped(): WallpapersConfig = copy(
        fitMode = if (fitMode in ConfigBounds.VALID_FIT_MODES) fitMode else "cover",
        intervalSec = if (intervalSec <= 0) 0 else intervalSec.coerceIn(ConfigBounds.INTERVAL_MIN, ConfigBounds.INTERVAL_MAX),
    )
}

@Serializable
data class SecurityConfig(
    @SerialName("admin_password_hash") val adminPasswordHash: String? = null,
    @SerialName("hide_standby_qr") val hideStandbyQr: Boolean = false,
    @SerialName("cast_pin_enabled") val castPinEnabled: Boolean = false,
    @SerialName("cast_pin_mode") val castPinMode: String = "dynamic",
    @SerialName("cast_pin_static") val castPinStatic: String = DEFAULT_STATIC_PIN,
    @SerialName("preemption_policy") val preemptionPolicy: String = "last_wins",
    @SerialName("managed_pairing_required") val managedPairingRequired: Boolean = false,
    @SerialName("diagnostics_enabled") val diagnosticsEnabled: Boolean = false,
) {
    fun clamped(fallbackStaticPin: String = DEFAULT_STATIC_PIN): SecurityConfig {
        val safeFallback = if (isValidStaticPin(fallbackStaticPin)) fallbackStaticPin else DEFAULT_STATIC_PIN
        return copy(
            castPinMode = if (castPinMode in ConfigBounds.VALID_PIN_MODES) castPinMode else "dynamic",
            castPinStatic = if (isValidStaticPin(castPinStatic)) castPinStatic else safeFallback,
            preemptionPolicy = if (preemptionPolicy in ConfigBounds.VALID_PREEMPTION_POLICIES) preemptionPolicy else "last_wins",
        )
    }

    companion object {
        const val DEFAULT_STATIC_PIN = "4829"

        fun isValidStaticPin(pin: String): Boolean =
            pin.length == 4 && pin.all { it in '0'..'9' }

        fun requireValidStaticPin(pin: String): String {
            if (!isValidStaticPin(pin)) {
                throw IllegalArgumentException("Static cast PIN must be exactly 4 digits (0000-9999)")
            }
            return pin
        }
    }
}

@Serializable
enum class DiscoveryMode {
    @SerialName("auto") AUTO,
    @SerialName("prefer_ipv4") PREFER_IPV4,
    @SerialName("ipv4_only") IPV4_ONLY,
}

@Serializable
enum class MirrorResolution(val longEdge: Int, val shortEdge: Int) {
    @SerialName("auto") AUTO(3840, 2160),
    @SerialName("1080p") HD(1920, 1080),
    @SerialName("2k") QHD(2560, 1440),
    @SerialName("4k") UHD(3840, 2160),
    @SerialName("5k") FIVE_K(5120, 2880),
}

@Serializable
enum class MirrorFrameRate {
    @SerialName("auto") AUTO,
    @SerialName("30") FPS30,
    @SerialName("60") FPS60,
}

@Serializable
data class SystemConfig(
    @SerialName("airplay_resolution") val airPlayResolution: MirrorResolution = MirrorResolution.AUTO,
    @SerialName("airplay_fps") val airPlayFps: MirrorFrameRate = MirrorFrameRate.AUTO,
    @SerialName("discovery_mode") val discoveryMode: DiscoveryMode = DiscoveryMode.AUTO,
    @SerialName("auto_start_on_boot") val autoStartOnBoot: Boolean = true,
    @SerialName("keep_screen_on") val keepScreenOn: Boolean = true,
    @SerialName("oled_pixel_shift") val oledPixelShift: Boolean = false,
    @SerialName("show_diagnostics_hud") val showDiagnosticsHud: Boolean = false,
    @SerialName("web_port") val webPort: Int = DEFAULT_WEB_PORT,
    @SerialName("control_port") val controlPort: Int = DEFAULT_CONTROL_PORT,
) {
    fun clamped(): SystemConfig = copy(
        webPort = webPort.coerceIn(1024, 65535),
        controlPort = controlPort.coerceIn(1024, 65535),
    )
}

@Serializable
data class QuickScreenConfig(
    @SerialName("schema_version") val schemaVersion: Int = ConfigBounds.SCHEMA_VERSION,
    @SerialName("device_id") val deviceId: String = generateDeviceId(),
    @SerialName("brand") val brand: BrandConfig = BrandConfig(),
    @SerialName("room") val room: RoomConfig = RoomConfig(),
    @SerialName("display") val display: DisplayConfig = DisplayConfig(),
    @SerialName("wallpapers") val wallpapers: WallpapersConfig = WallpapersConfig(),
    @SerialName("security") val security: SecurityConfig = SecurityConfig(),
    @SerialName("system") val system: SystemConfig = SystemConfig(),
) {
    fun clamped(): QuickScreenConfig = copy(
        schemaVersion = ConfigBounds.SCHEMA_VERSION,
        deviceId = deviceId.ifBlank { generateDeviceId() },
        brand = brand.clamped(),
        room = room.clamped(),
        display = display.clamped(),
        wallpapers = wallpapers.clamped(),
        security = security.clamped(),
        system = system.clamped(),
    )

    fun resolvedBroadcastName(): String =
        room.customBroadcastName?.trim()?.takeIf { it.isNotEmpty() } ?: room.roomName

    companion object {
        private val random = SecureRandom()

        fun generateDeviceId(): String {
            val bytes = ByteArray(4)
            random.nextBytes(bytes)
            val hex = bytes.joinToString("") { "%02x".format(it) }
            return "qs-$hex"
        }
    }
}
