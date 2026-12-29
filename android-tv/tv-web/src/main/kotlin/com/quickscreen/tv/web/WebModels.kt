package com.quickscreen.tv.web

import com.quickscreen.tv.config.ConfigBounds
import com.quickscreen.tv.config.DiscoveryMode
import com.quickscreen.tv.config.MirrorFrameRate
import com.quickscreen.tv.config.MirrorResolution
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.security.ApprovedPairingSession
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
data class PairingSessionDto(
    @SerialName("session_id") val sessionId: String,
    @SerialName("client_label") val clientLabel: String,
    @SerialName("remote_address") val remoteAddress: String,
    @SerialName("approved_at_ms") val approvedAtMs: Long,
    @SerialName("expires_at_ms") val expiresAtMs: Long,
)

fun ApprovedPairingSession.toDto(): PairingSessionDto = PairingSessionDto(
    sessionId = sessionId,
    clientLabel = clientLabel,
    remoteAddress = remoteAddress,
    approvedAtMs = approvedAtMs,
    expiresAtMs = expiresAtMs,
)

@Serializable
data class PairingCreateRequest(
    @SerialName("client_label") val clientLabel: String? = null,
)

@Serializable
data class PairingRequestResponse(
    @SerialName("request_id") val requestId: String,
    @SerialName("verification_code") val verificationCode: String,
    @SerialName("poll_secret") val pollSecret: String,
    @SerialName("client_label") val clientLabel: String,
    @SerialName("remote_address") val remoteAddress: String,
    @SerialName("expires_at_ms") val expiresAtMs: Long,
)

@Serializable
data class PairingStatusResponse(
    @SerialName("status") val status: String,
    @SerialName("expires_at_ms") val expiresAtMs: Long? = null,
    @SerialName("pairing_token") val pairingToken: String? = null,
    @SerialName("session") val session: PairingSessionDto? = null,
)

@Serializable
data class PairingSessionsResponse(
    @SerialName("managed_pairing_required") val managedPairingRequired: Boolean,
    @SerialName("sessions") val sessions: List<PairingSessionDto>,
)

@Serializable
data class PairingRevokeResponse(
    @SerialName("revoked") val revoked: Boolean,
    @SerialName("session_id") val sessionId: String,
)

@Serializable
data class BootstrapResponse(
    @SerialName("device_id") val deviceId: String,
    @SerialName("app_version") val appVersion: String,
    @SerialName("room_name") val roomName: String,
    @SerialName("auth_required") val authRequired: Boolean,
    @SerialName("cast_state") val castState: String,
    @SerialName("active_caster") val activeCaster: String? = null,
    @SerialName("active_mode") val activeMode: String? = null,
    @SerialName("lan_ip") val lanIp: String,
    @SerialName("web_port") val webPort: Int,
    @SerialName("control_port") val controlPort: Int,
    @SerialName("quick_code") val quickCode: String? = null,
    @SerialName("max_wallpaper_width") val maxWallpaperWidth: Int = 3840,
    @SerialName("max_wallpaper_height") val maxWallpaperHeight: Int = 2160,
    @SerialName("display_px") val displayPixels: String? = null,
    @SerialName("max_res") val maxRes: String = "1920x1080@60",
    @SerialName("codec_caps") val codecCaps: String = "",
    @SerialName("supported_codecs") val supportedCodecs: List<String> = emptyList(),
    @SerialName("discovery_probe") val discoveryProbe: Boolean = false,
    @SerialName("diagnostics_supported") val diagnosticsSupported: Boolean = false,
    @SerialName("diagnostics_v1") val diagnosticsV1: Boolean = false,
    @SerialName("diagnostics_pin_required") val diagnosticsPinRequired: Boolean = false,
    @SerialName("managed_pairing_required") val managedPairingRequired: Boolean = false,
    @SerialName("pairing_authorized") val pairingAuthorized: Boolean = true,
    @SerialName("pairing_session") val pairingSession: PairingSessionDto? = null,
    @SerialName("has_first_frame") val hasFirstFrame: Boolean = false,
    @SerialName("app_in_foreground") val appInForeground: Boolean = true,
    @SerialName("grace_remaining_sec") val graceRemainingSec: Int = 0,
    @SerialName("recovery_warning") val recoveryWarning: String? = null,
    @SerialName("write_protected") val writeProtected: Boolean = false,
)

@Serializable
data class LoginRequest(
    @SerialName("password") val password: String,
)

@Serializable
data class LoginResponse(
    @SerialName("token") val token: String,
    @SerialName("expires_in_sec") val expiresInSec: Long,
)

@Serializable
data class ConfigResponse(
    @SerialName("config_version") val configVersion: Long,
    @SerialName("config") val config: QuickScreenConfig,
    @SerialName("broadcast_name") val broadcastName: String,
    @SerialName("admin_password_set") val adminPasswordSet: Boolean = false,
    @SerialName("recovery_warning") val recoveryWarning: String? = null,
    @SerialName("write_protected") val writeProtected: Boolean = false,
)

@Serializable
data class BrandPatch(
    @SerialName("logo_visible") val logoVisible: Boolean? = null,
    @SerialName("logo_height_dp") val logoHeightDp: Int? = null,
    @SerialName("company_name") val companyName: String? = null,
    @SerialName("title_font_size_sp") val titleFontSizeSp: Int? = null,
)

@Serializable
data class RoomPatch(
    @SerialName("room_name") val roomName: String? = null,
    @SerialName("room_font_size_sp") val roomFontSizeSp: Int? = null,
    @SerialName("custom_broadcast_name") val customBroadcastName: String? = null,
    @SerialName("clear_custom_broadcast_name") val clearCustomBroadcastName: Boolean? = null,
)

@Serializable
data class DisplayPatch(
    @SerialName("layout") val layout: String? = null,
    @SerialName("card_theme") val cardTheme: String? = null,
    @SerialName("info_align") val infoAlign: String? = null,
    @SerialName("clock_24h") val clock24h: Boolean? = null,
    @SerialName("time_font_size_sp") val timeFontSizeSp: Int? = null,
    @SerialName("show_date") val showDate: Boolean? = null,
    @SerialName("date_font_size_sp") val dateFontSizeSp: Int? = null,
    @SerialName("show_wifi_hint") val showWifiHint: Boolean? = null,
    @SerialName("wifi_ssid") val wifiSsid: String? = null,
    @SerialName("wifi_password") val wifiPassword: String? = null,
    @SerialName("show_quick_code") val showQuickCode: Boolean? = null,
    @SerialName("welcome_notice") val welcomeNotice: String? = null,
    @SerialName("panel_width_pct") val panelWidthPct: Int? = null,
    @SerialName("panel_margin_top_dp") val panelMarginTopDp: Int? = null,
    @SerialName("panel_margin_bottom_dp") val panelMarginBottomDp: Int? = null,
    @SerialName("panel_margin_left_dp") val panelMarginLeftDp: Int? = null,
    @SerialName("panel_margin_right_dp") val panelMarginRightDp: Int? = null,
    @SerialName("panel_bg_opacity_pct") val panelBgOpacityPct: Int? = null,
    @SerialName("loading_scale_pct") val loadingScalePct: Int? = null,
    @SerialName("qr_size_dp") val qrSizeDp: Int? = null,
    @SerialName("qr_show_text") val qrShowText: Boolean? = null,
)

@Serializable
data class WallpapersPatch(
    @SerialName("fit_mode") val fitMode: String? = null,
    @SerialName("interval_sec") val intervalSec: Int? = null,
    @SerialName("dynamic_motion") val dynamicMotion: Boolean? = null,
    @SerialName("hdr_enabled") val hdrEnabled: Boolean? = null,
    @SerialName("uhd_decode") val uhdDecode: Boolean? = null,
)

@Serializable
data class SecurityPatch(
    @SerialName("hide_standby_qr") val hideStandbyQr: Boolean? = null,
    @SerialName("cast_pin_enabled") val castPinEnabled: Boolean? = null,
    @SerialName("cast_pin_mode") val castPinMode: String? = null,
    @SerialName("cast_pin_static") val castPinStatic: String? = null,
    @SerialName("preemption_policy") val preemptionPolicy: String? = null,
    @SerialName("new_admin_password") val newAdminPassword: String? = null,
    @SerialName("clear_admin_password") val clearAdminPassword: Boolean? = null,
    @SerialName("managed_pairing_required") val managedPairingRequired: Boolean? = null,
    @SerialName("diagnostics_enabled") val diagnosticsEnabled: Boolean? = null,
)

@Serializable
data class SystemPatch(
    @SerialName("airplay_resolution") val airPlayResolution: MirrorResolution? = null,
    @SerialName("airplay_fps") val airPlayFps: MirrorFrameRate? = null,
    @SerialName("discovery_mode") val discoveryMode: DiscoveryMode? = null,
    @SerialName("auto_start_on_boot") val autoStartOnBoot: Boolean? = null,
    @SerialName("keep_screen_on") val keepScreenOn: Boolean? = null,
    @SerialName("oled_pixel_shift") val oledPixelShift: Boolean? = null,
    @SerialName("show_diagnostics_hud") val showDiagnosticsHud: Boolean? = null,
    @SerialName("web_port") val webPort: Int? = null,
    @SerialName("control_port") val controlPort: Int? = null,
)

@Serializable
data class ConfigPatchRequest(
    @SerialName("brand") val brand: BrandPatch? = null,
    @SerialName("room") val room: RoomPatch? = null,
    @SerialName("display") val display: DisplayPatch? = null,
    @SerialName("wallpapers") val wallpapers: WallpapersPatch? = null,
    @SerialName("security") val security: SecurityPatch? = null,
    @SerialName("system") val system: SystemPatch? = null,
)

@Serializable
data class WallpaperOrderRequest(
    @SerialName("ids") val ids: List<String>,
)

@Serializable
data class DisconnectResponse(
    @SerialName("disconnected") val disconnected: Boolean,
    @SerialName("cast_state") val castState: String,
)

@Serializable
data class UpdateCheckResponse(
    @SerialName("current_version") val currentVersion: String,
    @SerialName("latest_version") val latestVersion: String? = null,
    @SerialName("update_available") val updateAvailable: Boolean = false,
    @SerialName("offline") val offline: Boolean = false,
    @SerialName("release_url") val releaseUrl: String? = null,
)

@Serializable
data class ApkUploadResponse(
    @SerialName("accepted") val accepted: Boolean,
    @SerialName("package_name") val packageName: String = "",
    @SerialName("file_name") val fileName: String = "",
    @SerialName("version_code") val versionCode: Long? = null,
    @SerialName("stage") val stage: String = "awaiting_tv_confirm",
    @SerialName("error_code") val errorCode: String? = null,
    @SerialName("error") val error: String? = null,
)

@Serializable
data class ErrorResponse(
    @SerialName("error") val error: String,
    @SerialName("error_code") val errorCode: String? = null,
)

@Serializable
data class BrandStylePreview(
    @SerialName("type") val type: String = "PREVIEW_BRAND_STYLE",
    @SerialName("logo_height_dp") val logoHeightDp: Int = ConfigBounds.LOGO_HEIGHT_DEFAULT,
    @SerialName("title_font_size_sp") val titleFontSizeSp: Int = ConfigBounds.TITLE_FONT_DEFAULT,
    @SerialName("time_font_size_sp") val timeFontSizeSp: Int = ConfigBounds.TIME_FONT_DEFAULT,
    @SerialName("date_font_size_sp") val dateFontSizeSp: Int = ConfigBounds.DATE_FONT_DEFAULT,
    @SerialName("room_font_size_sp") val roomFontSizeSp: Int = ConfigBounds.ROOM_FONT_DEFAULT,
    @SerialName("info_align") val infoAlign: String = "left",
    @SerialName("panel_width_pct") val panelWidthPct: Int = ConfigBounds.PANEL_WIDTH_PCT_DEFAULT,
    @SerialName("panel_margin_top_dp") val panelMarginTopDp: Int = ConfigBounds.PANEL_MARGIN_TOP_DEFAULT,
    @SerialName("panel_margin_bottom_dp") val panelMarginBottomDp: Int = ConfigBounds.PANEL_MARGIN_BOTTOM_DEFAULT,
    @SerialName("panel_margin_left_dp") val panelMarginLeftDp: Int = ConfigBounds.PANEL_MARGIN_LEFT_DEFAULT,
    @SerialName("panel_margin_right_dp") val panelMarginRightDp: Int = ConfigBounds.PANEL_MARGIN_RIGHT_DEFAULT,
    @SerialName("panel_bg_opacity_pct") val panelBgOpacityPct: Int = ConfigBounds.PANEL_BG_OPACITY_DEFAULT,
    @SerialName("qr_size_dp") val qrSizeDp: Int = ConfigBounds.QR_SIZE_DP_DEFAULT,
    @SerialName("qr_show_text") val qrShowText: Boolean = true,
    @SerialName("config_version") val configVersion: Long? = null,
    @SerialName("client_id") val clientId: String? = null,
) {
    fun clamped(): BrandStylePreview = copy(
        type = "PREVIEW_BRAND_STYLE",
        logoHeightDp = logoHeightDp.coerceIn(ConfigBounds.LOGO_HEIGHT_MIN, ConfigBounds.LOGO_HEIGHT_MAX),
        titleFontSizeSp = titleFontSizeSp.coerceIn(ConfigBounds.TITLE_FONT_MIN, ConfigBounds.TITLE_FONT_MAX),
        timeFontSizeSp = timeFontSizeSp.coerceIn(ConfigBounds.TIME_FONT_MIN, ConfigBounds.TIME_FONT_MAX),
        dateFontSizeSp = dateFontSizeSp.coerceIn(ConfigBounds.DATE_FONT_MIN, ConfigBounds.DATE_FONT_MAX),
        roomFontSizeSp = roomFontSizeSp.coerceIn(ConfigBounds.ROOM_FONT_MIN, ConfigBounds.ROOM_FONT_MAX),
        infoAlign = if (infoAlign in ConfigBounds.VALID_INFO_ALIGNS) infoAlign else "left",
        panelWidthPct = panelWidthPct.coerceIn(ConfigBounds.PANEL_WIDTH_PCT_MIN, ConfigBounds.PANEL_WIDTH_PCT_MAX),
        panelMarginTopDp = panelMarginTopDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginBottomDp = panelMarginBottomDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginLeftDp = panelMarginLeftDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelMarginRightDp = panelMarginRightDp.coerceIn(ConfigBounds.PANEL_MARGIN_MIN, ConfigBounds.PANEL_MARGIN_MAX),
        panelBgOpacityPct = panelBgOpacityPct.coerceIn(ConfigBounds.PANEL_BG_OPACITY_MIN, ConfigBounds.PANEL_BG_OPACITY_MAX),
        qrSizeDp = qrSizeDp.coerceIn(ConfigBounds.QR_SIZE_DP_MIN, ConfigBounds.QR_SIZE_DP_MAX),
    )
}

@Serializable
data class StateSnapshotEvent(
    @SerialName("type") val type: String = "STATE_SNAPSHOT",
    @SerialName("config_version") val configVersion: Long,
    @SerialName("cast_state") val castState: String,
    @SerialName("active_caster") val activeCaster: String? = null,
    @SerialName("active_mode") val activeMode: String? = null,
    @SerialName("lan_ip") val lanIp: String,
    @SerialName("quick_code") val quickCode: String? = null,
    @SerialName("managed_pairing_required") val managedPairingRequired: Boolean = false,
    @SerialName("pairing_authorized") val pairingAuthorized: Boolean = true,
    @SerialName("pairing_session") val pairingSession: PairingSessionDto? = null,
    @SerialName("has_first_frame") val hasFirstFrame: Boolean = false,
    @SerialName("app_in_foreground") val appInForeground: Boolean = true,
    @SerialName("grace_remaining_sec") val graceRemainingSec: Int = 0,
)

@Serializable
data class WsErrorEvent(
    @SerialName("type") val type: String,
    @SerialName("error_code") val errorCode: String,
    @SerialName("error") val error: String,
)

fun interface UpdateChecker {
    suspend fun check(): UpdateCheckResponse
}

/** Local observations only. No peer identifiers, IPs, TXT contents or session data. */
@Serializable
data class DiscoveryStatus(
    val backend: String = "pending",
    val applied: DiscoveryMode? = null,
    val addresses: String = "pending",
    val reception: String = "unknown",
    val fallback: Boolean = false,
    val busy: Boolean = false,
    val local: String = "pending",
    val registered: List<String> = emptyList(),
    @SerialName("last_peer_seconds") val lastPeerSeconds: Long? = null,
    @SerialName("last_send_seconds") val lastSendSeconds: Long? = null,
    val probes: Int = 0,
    val repairs: Int = 0,
    @SerialName("last_repair") val lastRepair: String? = null,
    @SerialName("lock_held") val lockHeld: Boolean? = null,
)
