package com.quickscreen.tv.web

import com.quickscreen.tv.backup.ApkUpdateValidator
import com.quickscreen.tv.backup.BackupArchiveException
import com.quickscreen.tv.backup.BackupArchiveService
import com.quickscreen.tv.config.ConfigWriteProtectedException
import com.quickscreen.tv.config.DEFAULT_WEB_PORT
import com.quickscreen.tv.config.QuickConnectCode
import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.QuickScreenConfigRepository
import com.quickscreen.tv.config.SecurityConfig
import com.quickscreen.tv.coordinator.CastSessionCoordinator
import com.quickscreen.tv.coordinator.CastState
import com.quickscreen.tv.security.ManagedPairingRegistry
import com.quickscreen.tv.security.PairingPollResult
import io.ktor.http.ContentDisposition
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.PartData
import io.ktor.http.content.forEachPart
import io.ktor.serialization.kotlinx.json.json
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.createApplicationPlugin
import io.ktor.server.application.install
import io.ktor.server.cio.CIO
import io.ktor.server.cio.CIOApplicationEngine
import io.ktor.server.engine.EmbeddedServer
import io.ktor.server.engine.embeddedServer
import io.ktor.server.plugins.contentnegotiation.ContentNegotiation
import io.ktor.server.plugins.statuspages.StatusPages
import io.ktor.server.request.receive
import io.ktor.server.request.receiveMultipart
import io.ktor.server.request.receiveText
import io.ktor.server.response.header
import io.ktor.server.response.respond
import io.ktor.server.response.respondBytes
import io.ktor.server.response.respondFile
import io.ktor.server.response.respondText
import io.ktor.server.routing.delete
import io.ktor.server.routing.get
import io.ktor.server.routing.patch
import io.ktor.server.routing.post
import io.ktor.server.routing.put
import io.ktor.server.routing.routing
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.server.websocket.WebSockets
import io.ktor.server.websocket.webSocket
import io.ktor.utils.io.readAvailable
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.close
import io.ktor.websocket.readText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.net.HttpURLConnection
import java.net.URI
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.atomic.AtomicLong

class WebAdminServer(
    private val configRepository: QuickScreenConfigRepository,
    private val coordinator: CastSessionCoordinator,
    private val mediaDir: Path,
    private val updatesDir: Path,
    private val lanIpProvider: () -> String = { "127.0.0.1" },
    private val appVersion: String = "1.0.0",
    private val maxWallpaperWidth: Int = 3840,
    private val maxWallpaperHeight: Int = 2160,
    private val authService: AuthService = AuthService(),
    private val backupArchiveService: BackupArchiveService = BackupArchiveService(),
    private val apkUpdateValidator: ApkUpdateValidator = ApkUpdateValidator(),
    private val updateChecker: UpdateChecker = GitHubReleaseUpdateChecker(appVersion),
    private val apkInstallTrigger: (Path) -> Unit = {},
    private val staticAssetsProvider: (String) -> ByteArray? = ::loadClasspathWebAsset,
    private val host: String = "0.0.0.0",
    private val port: Int = DEFAULT_WEB_PORT,
    private val maxWallpaperWidthProvider: () -> Int = { maxWallpaperWidth },
    private val maxWallpaperHeightProvider: () -> Int = { maxWallpaperHeight },
    private val controlPortProvider: () -> Int = {
        val qsdPort = coordinator.engineHealth.value.qsdPort
        if (qsdPort > 0) qsdPort else configRepository.current.system.controlPort
    },
    private val previewIdleTimeoutMs: Long = 10_000L,
    private val pairingRegistry: ManagedPairingRegistry = ManagedPairingRegistry(),
    private val pairingApprovedProvider: (() -> Boolean)? = null,
    // null means that the listening receiver does not implement diagnostics.
    private val diagnosticsAvailable: () -> Boolean? = { null },
) {
    private data class WsClientSession(
        val session: DefaultWebSocketServerSession,
        val token: String?,
        val epoch: Long,
        @Volatile var pairingToken: String? = null,
        @Volatile var pairingSessionId: String? = null,
    )

    private data class WsAuthFrame(
        val token: String? = null,
        val pairingToken: String? = null,
    )

    private val json = Json {
        encodeDefaults = true
        ignoreUnknownKeys = true
        explicitNulls = true
    }
    private val mediaStorage = MediaStorageService(mediaDir)
    private val wsClients = CopyOnWriteArraySet<WsClientSession>()
    private val authEpoch = AtomicLong(0L)
    private val previewLock = Any()
    private val pairingRevocationListener: (String?) -> Unit = { revokedSessionId ->
        onPairingRevoked(revokedSessionId)
    }

    @Volatile
    private var activePreviewOwner: WsClientSession? = null
    private var previewIdleJob: Job? = null

    private val _liveBrandPreview = MutableStateFlow<BrandStylePreview?>(null)
    val liveBrandPreview: StateFlow<BrandStylePreview?> = _liveBrandPreview.asStateFlow()

    private var serverScope: CoroutineScope? = null
    private var engine: EmbeddedServer<CIOApplicationEngine, CIOApplicationEngine.Configuration>? = null

    @Volatile
    var actualPort: Int = port
        private set

    fun start() {
        Files.createDirectories(mediaDir)
        Files.createDirectories(updatesDir)
        pairingRegistry.addRevocationListener(pairingRevocationListener)

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        serverScope = scope

        val sameOriginGuard = createApplicationPlugin("SameOriginGuard") {
            onCall { call ->
                val origin = call.request.headers[HttpHeaders.Origin]
                if (!origin.isNullOrBlank() && !isAllowedOrigin(origin, call.request.headers[HttpHeaders.Host])) {
                    call.respond(HttpStatusCode.Forbidden, ErrorResponse("Cross-origin request blocked"))
                }
            }
        }

        val srv = embeddedServer(CIO, host = host, port = port) {
            install(ContentNegotiation) {
                json(this@WebAdminServer.json)
            }
            install(WebSockets)
            install(sameOriginGuard)
            install(StatusPages) {
                exception<MediaStorageException> { call, cause ->
                    call.respond(HttpStatusCode.BadRequest, ErrorResponse(cause.message ?: "Invalid media upload"))
                }
                exception<BackupArchiveException> { call, cause ->
                    call.respond(HttpStatusCode.BadRequest, ErrorResponse(cause.message ?: "Invalid backup archive"))
                }
                exception<ConfigWriteProtectedException> { call, cause ->
                    call.respond(HttpStatusCode.Conflict, ErrorResponse(cause.message ?: "Config is write-protected"))
                }
                exception<IllegalArgumentException> { call, cause ->
                    call.respond(HttpStatusCode.BadRequest, ErrorResponse(cause.message ?: "Bad request"))
                }
            }

            routing {
                // Static SPA files
                get("/") { call.respondStaticAsset("index.html", ContentType.Text.Html) }
                get("/index.html") { call.respondStaticAsset("index.html", ContentType.Text.Html) }
                get("/styles.css") { call.respondStaticAsset("styles.css", ContentType.Text.CSS) }
                get("/app.mjs") { call.respondStaticAsset("app.mjs", ContentType.Application.JavaScript) }
                get("/client-logic.mjs") { call.respondStaticAsset("client-logic.mjs", ContentType.Application.JavaScript) }

                get("/heic.mjs") { call.respondStaticAsset("heic.mjs", ContentType.Application.JavaScript) }
                get("/libheif.mjs") { call.respondStaticAsset("libheif.mjs", ContentType.Application.JavaScript) }
                get("/libheif-license.txt") { call.respondStaticAsset("libheif-license.txt", ContentType.Text.Plain) }

                // Uploaded media files
                get("/media/{fileName}") {
                    val fileName = call.parameters["fileName"].orEmpty()
                    val file = mediaStorage.publicMediaFile(fileName)
                    if (file == null || !Files.isRegularFile(file)) {
                        call.respond(HttpStatusCode.NotFound, ErrorResponse("Media not found"))
                        return@get
                    }
                    call.respondFile(file.toFile())
                }

                // Public endpoints
                get("/api/v1/bootstrap") {
                    val cfg = configRepository.current
                    val snap = coordinator.state.value
                    val lanIp = lanIpProvider()
                    val activeControlPort = controlPortProvider()
                    val diagnostics = diagnosticsAvailable()
                    val pairingToken = call.request.headers[HEADER_PAIRING_TOKEN]?.trim()
                    val pairingSession = pairingRegistry.findSessionByToken(pairingToken)
                    val managedRequired = cfg.security.managedPairingRequired
                    val pairingAuthorized = !managedRequired ||
                        pairingSession != null ||
                        (pairingApprovedProvider?.invoke() == true)
                    call.respond(
                        BootstrapResponse(
                            deviceId = cfg.deviceId,
                            appVersion = appVersion,
                            roomName = cfg.room.roomName,
                            authRequired = !cfg.security.adminPasswordHash.isNullOrBlank(),
                            castState = snap.state.name,
                            activeCaster = null, // Public discovery never includes sender identity.
                            activeMode = snap.activeMode,
                            lanIp = lanIp,
                            webPort = actualPort,
                            controlPort = activeControlPort,
                            quickCode = QuickConnectCode.encodeOrNull(lanIp, activeControlPort),
                            maxWallpaperWidth = maxWallpaperWidthProvider(),
                            maxWallpaperHeight = maxWallpaperHeightProvider(),
                            displayPixels = coordinator.displayPixels(),
                            maxRes = coordinator.maxResolution(),
                            codecCaps = coordinator.codecCapabilities(),
                            supportedCodecs = coordinator.supportedCodecsList(),
                            diagnosticsSupported = diagnostics != null,
                            diagnosticsV1 = diagnostics == true && cfg.security.diagnosticsEnabled &&
                                snap.state == CastState.IDLE,
                            diagnosticsPinRequired = cfg.security.castPinEnabled,
                            managedPairingRequired = managedRequired,
                            pairingAuthorized = pairingAuthorized,
                            pairingSession = pairingSession?.toDto(),
                            hasFirstFrame = snap.hasFirstFrame,
                            appInForeground = snap.appInForeground,
                            graceRemainingSec = snap.graceRemainingSec,
                            recoveryWarning = configRepository.recoveryWarning,
                            writeProtected = configRepository.isWriteProtected,
                        ),
                    )
                }

                post("/api/v1/auth/login") {
                    val req = call.receive<LoginRequest>()
                    val storedHash = configRepository.current.security.adminPasswordHash
                    if (storedHash.isNullOrBlank()) {
                        call.respond(authService.issueToken())
                        return@post
                    }
                    if (!authService.verifyPassword(req.password, storedHash)) {
                        call.respond(HttpStatusCode.Unauthorized, ErrorResponse("Invalid admin password"))
                        return@post
                    }
                    call.respond(authService.issueToken())
                }

                // Managed Pairing endpoints (require admin password if set; never require pairing to request pairing)
                post("/api/v1/pairing/request") {
                    if (!call.requireAuthorized(requirePairing = false)) return@post
                    val rawBody = runCatching { call.receiveText() }.getOrDefault("").trim()
                    val req = if (rawBody.isNotEmpty()) {
                        runCatching { json.decodeFromString(PairingCreateRequest.serializer(), rawBody) }.getOrNull()
                    } else {
                        null
                    }
                    val clientLabel = req?.clientLabel?.takeIf { it.isNotBlank() }
                        ?: call.request.headers[HttpHeaders.UserAgent]?.take(60)
                        ?: "Web 管理员"
                    val remoteAddr = call.request.local.remoteAddress.ifBlank { "unknown" }
                    val creation = pairingRegistry.createRequest(
                        clientLabel = clientLabel,
                        remoteAddress = remoteAddr,
                    )
                    call.respond(
                        PairingRequestResponse(
                            requestId = creation.request.requestId,
                            verificationCode = creation.request.verificationCode,
                            pollSecret = creation.pollSecret,
                            clientLabel = creation.request.clientLabel,
                            remoteAddress = creation.request.remoteAddress,
                            expiresAtMs = creation.request.expiresAtMs,
                        ),
                    )
                }

                get("/api/v1/pairing/status/{requestId}") {
                    if (!call.requireAuthorized(requirePairing = false)) return@get
                    val requestId = call.parameters["requestId"].orEmpty()
                    val pollSecret = call.request.headers[HEADER_PAIRING_SECRET]?.trim()
                    if (pollSecret.isNullOrBlank()) {
                        call.respond(
                            HttpStatusCode.Forbidden,
                            ErrorResponse("Missing $HEADER_PAIRING_SECRET header", errorCode = "PAIRING_SECRET_REQUIRED"),
                        )
                        return@get
                    }
                    when (val result = pairingRegistry.pollStatus(requestId, pollSecret)) {
                        PairingPollResult.NotFound -> {
                            call.respond(HttpStatusCode.NotFound, PairingStatusResponse(status = "not_found"))
                        }
                        is PairingPollResult.Pending -> {
                            call.respond(
                                PairingStatusResponse(
                                    status = "pending",
                                    expiresAtMs = result.expiresAtMs,
                                ),
                            )
                        }
                        is PairingPollResult.Approved -> {
                            call.respond(
                                PairingStatusResponse(
                                    status = "approved",
                                    expiresAtMs = result.session.expiresAtMs,
                                    pairingToken = result.pairingToken,
                                    session = result.session.toDto(),
                                ),
                            )
                        }
                        PairingPollResult.Rejected -> {
                            call.respond(PairingStatusResponse(status = "rejected"))
                        }
                        PairingPollResult.Expired -> {
                            call.respond(PairingStatusResponse(status = "expired"))
                        }
                    }
                }

                get("/api/v1/pairing/sessions") {
                    if (!call.requireAuthorized(requirePairing = false)) return@get
                    call.respond(
                        PairingSessionsResponse(
                            managedPairingRequired = configRepository.current.security.managedPairingRequired,
                            sessions = pairingRegistry.approvedSessions.value.map { it.toDto() },
                        ),
                    )
                }

                delete("/api/v1/pairing/sessions/{sessionId}") {
                    if (!call.requireAuthorized(requirePairing = true)) return@delete
                    val sessionId = call.parameters["sessionId"].orEmpty()
                    val revoked = pairingRegistry.revokeSession(sessionId)
                    if (!revoked) {
                        call.respond(HttpStatusCode.NotFound, ErrorResponse("Pairing session not found"))
                        return@delete
                    }
                    call.respond(PairingRevokeResponse(revoked = true, sessionId = sessionId))
                }

                // Protected REST endpoints
                get("/api/v1/config") {
                    if (!call.requireAuthorized(requirePairing = false)) return@get
                    call.respond(currentConfigResponse())
                }

                patch("/api/v1/config") {
                    if (!call.requireAuthorized(requirePairing = true)) return@patch
                    val rawBody = call.receiveText()
                    val rootObj = runCatching { json.parseToJsonElement(rawBody).jsonObject }
                        .getOrElse { throw IllegalArgumentException("Invalid JSON payload") }
                    val patch = runCatching { json.decodeFromJsonElement<ConfigPatchRequest>(rootObj) }
                        .getOrElse { throw IllegalArgumentException("Invalid config patch payload: ${it.message}") }

                    val explicitClearCustomBroadcast = shouldClearCustomBroadcastName(rootObj, patch)
                    val passwordMutated = patch.security?.clearAdminPassword == true ||
                        !patch.security?.newAdminPassword.isNullOrBlank()
                    val prevManagedPairing = configRepository.current.security.managedPairingRequired

                    if (patch.security?.diagnosticsEnabled == true &&
                        !mayEnableDiagnostics(configRepository.current.security, call.request.local.remoteAddress)
                    ) {
                        call.respond(HttpStatusCode.Forbidden, ErrorResponse("请先设置管理员密码或启用受管配对，再允许完整检测"))
                        return@patch
                    }

                    // Validate static PIN before committing anything
                    patch.security?.castPinStatic?.let { SecurityConfig.requireValidStaticPin(it) }

                    val updated = configRepository.update { cfg ->
                        applyPatch(cfg, patch, explicitClearCustomBroadcast)
                    }
                    val managedPairingEnabledNow = !prevManagedPairing && updated.security.managedPairingRequired
                    commitConfigUpdate(
                        updated = updated,
                        revokeSessions = passwordMutated,
                        enforceManagedPairingOnWs = managedPairingEnabledNow,
                    )
                    call.respond(currentConfigResponse())
                }

                post("/api/v1/media/logo") {
                    if (!call.requireAuthorized(requirePairing = true)) return@post
                    val stagingDir = Files.createTempDirectory("qs-logo-upload-")
                    try {
                        val multipart = call.receiveMultipart(formFieldLimit = mediaStorage.maxLogoBytes + 64 * 1024)
                        var tempFile: Path? = null
                        var originalName: String? = null
                        var contentType: String? = null
                        multipart.forEachPart { part ->
                            if (part is PartData.FileItem && tempFile == null) {
                                originalName = part.originalFileName
                                contentType = part.contentType?.toString()
                                tempFile = streamPartToBoundedTempFile(
                                    part = part,
                                    maxBytes = mediaStorage.maxLogoBytes,
                                    tempDir = stagingDir,
                                    prefix = "logo-",
                                    limitErrorMessage = "Logo file size must not exceed ${mediaStorage.maxLogoBytes / (1024 * 1024)} MB",
                                )
                            }
                            part.dispose()
                        }
                        val staged = tempFile
                            ?: return@post call.respond(HttpStatusCode.BadRequest, ErrorResponse("Missing logo file part"))

                        val relPath = mediaStorage.saveLogoFromFile(staged, originalName, contentType, deferCleanup = true)
                        val updated = configRepository.update { cfg ->
                            cfg.copy(brand = cfg.brand.copy(logoFile = relPath, logoVisible = true))
                        }
                        mediaStorage.cleanupPreviousLogos(keepLogoPath = relPath)
                        commitConfigUpdate(updated)
                        call.respond(currentConfigResponse())
                    } finally {
                        deleteRecursively(stagingDir)
                    }
                }

                delete("/api/v1/media/logo") {
                    if (!call.requireAuthorized(requirePairing = true)) return@delete
                    mediaStorage.deleteLogo(configRepository.current.brand.logoFile)
                    val updated = configRepository.update { cfg ->
                        cfg.copy(brand = cfg.brand.copy(logoFile = null, logoVisible = false))
                    }
                    commitConfigUpdate(updated)
                    call.respond(currentConfigResponse())
                }

                post("/api/v1/media/wallpapers") {
                    if (!call.requireAuthorized(requirePairing = true)) return@post
                    val stagingDir = Files.createTempDirectory("qs-wp-upload-")
                    try {
                        val multipart = call.receiveMultipart(
                            formFieldLimit = mediaStorage.maxWallpaperBytes * mediaStorage.maxWallpaperCount,
                        )
                        val uploaded = mutableListOf<Triple<Path, String?, String?>>()
                        val ratio = call.request.queryParameters["heicHeadroom"]?.let {
                            it.toFloatOrNull()?.takeIf { value -> value in 1f..16f }
                                ?: throw MediaStorageException("Invalid HEIC headroom")
                        }
                        val parts = mutableMapOf<String, Path>()
                        val currentCount = configRepository.current.wallpapers.items.size
                        val maxRemaining = (mediaStorage.maxWallpaperCount - currentCount).coerceAtLeast(0)
                        var overflowed = false

                        multipart.forEachPart { part ->
                            if (part is PartData.FileItem) {
                                val key = part.name.orEmpty()
                                val maxFiles = if (ratio == null || maxRemaining == 0) maxRemaining else 3
                                if (uploaded.size >= maxFiles) {
                                    overflowed = true
                                } else {
                                    val staged = streamPartToBoundedTempFile(
                                        part = part,
                                        maxBytes = if (ratio != null && key == "original") mediaStorage.maxHeicBytes
                                            else mediaStorage.maxWallpaperBytes,
                                        tempDir = stagingDir,
                                        prefix = "wp-",
                                        limitErrorMessage = "Wallpaper exceeds upload limit (HEIC original 24 MiB, other images 8 MiB)",
                                    )
                                    if (ratio != null && parts.put(key, staged) != null)
                                        throw MediaStorageException("Duplicate HEIC component")
                                    uploaded += Triple(staged, part.originalFileName, part.contentType?.toString())
                                }
                            }
                            part.dispose()
                        }
                        if (overflowed) {
                            call.respond(
                                HttpStatusCode.BadRequest,
                                ErrorResponse("Wallpaper limit (${mediaStorage.maxWallpaperCount}) exceeded"),
                            )
                            return@post
                        }
                        if (uploaded.isEmpty()) {
                            call.respond(HttpStatusCode.BadRequest, ErrorResponse("No wallpaper files uploaded"))
                            return@post
                        }
                        val newItems = if (ratio != null) {
                            val name = uploaded.firstOrNull { it.first == parts["original"] }?.second
                            listOf(mediaStorage.saveHeic(parts, name, ratio))
                        } else uploaded.map { (stagedFile, name, ct) ->
                            mediaStorage.saveWallpaperFromFile(stagedFile, name, ct)
                        }
                        val updated = configRepository.update { cfg ->
                            cfg.copy(wallpapers = cfg.wallpapers.copy(items = cfg.wallpapers.items + newItems))
                        }
                        commitConfigUpdate(updated)
                        call.respond(currentConfigResponse())
                    } finally {
                        deleteRecursively(stagingDir)
                    }
                }

                put("/api/v1/media/wallpapers/order") {
                    if (!call.requireAuthorized(requirePairing = true)) return@put
                    val req = call.receive<WallpaperOrderRequest>()
                    val updated = configRepository.update { cfg ->
                        val byId = cfg.wallpapers.items.associateBy { it.id }
                        val ordered = req.ids.mapNotNull { byId[it] }
                        val remaining = cfg.wallpapers.items.filterNot { it.id in req.ids }
                        cfg.copy(wallpapers = cfg.wallpapers.copy(items = ordered + remaining))
                    }
                    commitConfigUpdate(updated)
                    call.respond(currentConfigResponse())
                }

                delete("/api/v1/media/wallpapers/{id}") {
                    if (!call.requireAuthorized(requirePairing = true)) return@delete
                    val targetId = call.parameters["id"].orEmpty()
                    val existing = configRepository.current.wallpapers.items.firstOrNull { it.id == targetId }
                        ?: return@delete call.respond(HttpStatusCode.NotFound, ErrorResponse("Wallpaper not found"))

                    mediaStorage.deleteMediaFile(existing.file)
                    val updated = configRepository.update { cfg ->
                        cfg.copy(wallpapers = cfg.wallpapers.copy(items = cfg.wallpapers.items.filterNot { it.id == targetId }))
                    }
                    commitConfigUpdate(updated)
                    call.respond(currentConfigResponse())
                }

                post("/api/v1/session/disconnect") {
                    if (!call.requireAuthorized(requirePairing = true)) return@post
                    val disconnected = coordinator.forceDisconnect()
                    broadcastSnapshot()
                    call.respond(
                        DisconnectResponse(
                            disconnected = disconnected,
                            castState = coordinator.state.value.state.name,
                        ),
                    )
                }

                get("/api/v1/backup/export") {
                    if (!call.requireAuthorized(requirePairing = false)) return@get
                    val exportDir = Files.createTempDirectory("qs-export-")
                    val exportFile = exportDir.resolve("quickscreen-${configRepository.current.deviceId}.qsbackup.zip")
                    try {
                        backupArchiveService.exportBackup(configRepository.current, mediaDir, exportFile)
                        call.response.header(
                            HttpHeaders.ContentDisposition,
                            ContentDisposition.Attachment.withParameter(
                                ContentDisposition.Parameters.FileName,
                                exportFile.fileName.toString(),
                            ).toString(),
                        )
                        call.respondFile(exportFile.toFile())
                    } finally {
                        deleteRecursively(exportDir)
                    }
                }

                post("/api/v1/backup/import") {
                    if (!call.requireAuthorized(requirePairing = true)) return@post
                    val keepRoomName = call.request.queryParameters["keep_room_name"]?.lowercase() != "false"
                    val fullRestore = call.request.queryParameters["full_restore"]?.lowercase() == "true"
                    val stagingDir = Files.createTempDirectory("qs-backup-upload-")
                    try {
                        val multipart = call.receiveMultipart(formFieldLimit = MAX_BACKUP_UPLOAD_BYTES)
                        var stagedZip: Path? = null
                        multipart.forEachPart { part ->
                            if (part is PartData.FileItem && stagedZip == null) {
                                stagedZip = streamPartToBoundedTempFile(
                                    part = part,
                                    maxBytes = MAX_BACKUP_UPLOAD_BYTES,
                                    tempDir = stagingDir,
                                    prefix = "backup-",
                                    limitErrorMessage = "Backup archive exceeds 128 MiB limit",
                                )
                            }
                            part.dispose()
                        }
                        val zipPath = stagedZip
                            ?: return@post call.respond(HttpStatusCode.BadRequest, ErrorResponse("Missing backup zip file"))

                        val prevHash = configRepository.current.security.adminPasswordHash
                        val prevManagedPairing = configRepository.current.security.managedPairingRequired
                        val imported = backupArchiveService.importBackup(
                            inputZip = zipPath,
                            targetMediaDir = mediaDir,
                            currentConfig = configRepository.current,
                            keepRoomName = keepRoomName,
                            fullRestore = fullRestore,
                        )
                        val saved = configRepository.save(imported)
                        val credentialsChanged = fullRestore || saved.security.adminPasswordHash != prevHash
                        val managedPairingEnabledNow = !prevManagedPairing && saved.security.managedPairingRequired
                        commitConfigUpdate(
                            updated = saved,
                            revokeSessions = credentialsChanged,
                            enforceManagedPairingOnWs = managedPairingEnabledNow,
                        )
                        call.respond(currentConfigResponse())
                    } finally {
                        deleteRecursively(stagingDir)
                    }
                }

                get("/api/v1/update/check") {
                    if (!call.requireAuthorized(requirePairing = false)) return@get
                    call.respond(updateChecker.check())
                }

                post("/api/v1/update/upload-apk") {
                    handleApkUpload(call)
                }

                post("/api/v1/system/apk") {
                    handleApkUpload(call)
                }

                // Real-time WebSocket events channel (authenticates via initial {"type":"AUTH","token":"...","pairing_token":"..."} message; never query string)
                webSocket("/ws/v1/events") {
                    val passwordRequired = !configRepository.current.security.adminPasswordHash.isNullOrBlank()
                    var authedToken: String? = null
                    var pairingToken: String? = call.request.headers[HEADER_PAIRING_TOKEN]?.trim()?.takeIf { it.isNotEmpty() }

                    if (passwordRequired) {
                        val headerToken = call.request.headers[HttpHeaders.Authorization]
                            ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }
                            ?.substring(7)
                            ?.trim()
                        if (authService.isValidToken(headerToken)) {
                            authedToken = headerToken
                        } else {
                            val firstFrame = withTimeoutOrNull(WS_AUTH_TIMEOUT_MS) { incoming.receiveCatching().getOrNull() }
                            val authText = (firstFrame as? Frame.Text)?.readText()
                            val parsedAuth = extractWsAuthFrame(authText)
                            if (parsedAuth == null || !authService.isValidToken(parsedAuth.token)) {
                                close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, "Unauthorized"))
                                return@webSocket
                            }
                            authedToken = parsedAuth.token
                            if (!parsedAuth.pairingToken.isNullOrBlank()) {
                                pairingToken = parsedAuth.pairingToken
                            }
                        }
                    }

                    val initialPairingSession = pairingRegistry.findSessionByToken(pairingToken)
                    val clientSession = WsClientSession(
                        session = this,
                        token = authedToken,
                        epoch = authEpoch.get(),
                        pairingToken = pairingToken,
                        pairingSessionId = initialPairingSession?.sessionId,
                    )
                    wsClients += clientSession
                    try {
                        send(Frame.Text(json.encodeToString(currentStateSnapshot(clientSession.pairingToken))))
                        for (frame in incoming) {
                            if (frame is Frame.Text) {
                                handleIncomingWsMessage(clientSession, frame.readText())
                            }
                        }
                    } finally {
                        wsClients -= clientSession
                        clearPreviewIfOwnedBy(clientSession)
                    }
                }
            }
        }

        srv.start(wait = false)
        engine = srv
        actualPort = runBlocking { srv.engine.resolvedConnectors().first().port }

        // Automatically broadcast STATE_SNAPSHOT whenever CastSessionCoordinator state changes
        scope.launch {
            coordinator.state.collect {
                broadcastSnapshot()
            }
        }
    }

    fun stop() {
        pairingRegistry.removeRevocationListener(pairingRevocationListener)
        clearActivePreview()
        engine?.stop(gracePeriodMillis = 200, timeoutMillis = 1_000)
        engine = null
        serverScope?.cancel()
        serverScope = null
        wsClients.clear()
    }

    /**
     * Immediately invalidates all issued Bearer tokens and closes every active WebSocket session.
     * Used on admin password change, TV remote password reset, and full backup restore.
     */
    fun revokeAllAuthSessions(reason: String = "Admin credentials changed") {
        authService.revokeAllTokens()
        authEpoch.incrementAndGet()
        clearActivePreview()
        val snapshot = wsClients.toList()
        wsClients.clear()
        val scope = serverScope
        if (scope != null) {
            scope.launch {
                for (client in snapshot) {
                    runCatching {
                        client.session.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, reason))
                    }
                }
            }
        }
    }

    private suspend fun handleApkUpload(call: ApplicationCall) {
        if (!call.requireAuthorized(requirePairing = true)) return
        val stagingDir = Files.createTempDirectory("qs-apk-upload-")
        try {
            val multipart = call.receiveMultipart(formFieldLimit = MAX_APK_UPLOAD_BYTES)
            var stagedApk: Path? = null
            var rawName: String? = null
            multipart.forEachPart { part ->
                if (part is PartData.FileItem && stagedApk == null) {
                    rawName = part.originalFileName
                    stagedApk = streamPartToBoundedTempFile(
                        part = part,
                        maxBytes = MAX_APK_UPLOAD_BYTES,
                        tempDir = stagingDir,
                        prefix = "apk-",
                        limitErrorMessage = "APK exceeds maximum 150 MiB limit",
                    )
                }
                part.dispose()
            }
            val staged = stagedApk
                ?: return call.respond(
                    HttpStatusCode.BadRequest,
                    ApkUploadResponse(
                        accepted = false,
                        stage = "precheck_failed",
                        errorCode = "MISSING_APK_FILE",
                        error = "Missing APK file",
                    ),
                )

            val safeName = (rawName ?: "update.apk")
                .substringAfterLast('/')
                .substringAfterLast('\\')
                .replace(Regex("[^A-Za-z0-9._-]"), "_")
                .let { if (it.endsWith(".apk", ignoreCase = true)) it else "$it.apk" }
            val finalPath = updatesDir.resolve(safeName)

            val validation = apkUpdateValidator.validate(staged)
            if (!validation.isValid) {
                call.respond(
                    HttpStatusCode.BadRequest,
                    ApkUploadResponse(
                        accepted = false,
                        packageName = validation.detectedPackageName.orEmpty(),
                        fileName = safeName,
                        versionCode = validation.detectedVersionCode,
                        stage = "precheck_failed",
                        errorCode = validation.errorCode ?: "PRECHECK_FAILED",
                        error = validation.error ?: "Invalid APK",
                    ),
                )
                return
            }

            Files.createDirectories(updatesDir)
            Files.move(staged, finalPath, StandardCopyOption.REPLACE_EXISTING)
            apkInstallTrigger(finalPath)
            call.respond(
                ApkUploadResponse(
                    accepted = true,
                    packageName = validation.detectedPackageName.orEmpty(),
                    fileName = safeName,
                    versionCode = validation.detectedVersionCode,
                    stage = "awaiting_tv_confirm",
                ),
            )
        } finally {
            deleteRecursively(stagingDir)
        }
    }

    private fun onPairingRevoked(revokedSessionId: String?) {
        val clientsToClose = mutableListOf<WsClientSession>()
        val managedRequired = configRepository.current.security.managedPairingRequired
        if (revokedSessionId == null) {
            clearActivePreview()
            for (client in wsClients) {
                if (client.pairingToken != null || managedRequired) {
                    clientsToClose += client
                }
            }
        } else {
            for (client in wsClients) {
                val matchesSession = client.pairingSessionId == revokedSessionId
                val noLongerValid = client.pairingToken != null && !pairingRegistry.isValidPairingToken(client.pairingToken)
                if (matchesSession || noLongerValid) {
                    clearPreviewIfOwnedBy(client)
                    clientsToClose += client
                }
            }
        }

        if (clientsToClose.isEmpty()) return
        for (client in clientsToClose) {
            wsClients -= client
        }
        val scope = serverScope ?: return
        val reason = if (revokedSessionId == null) "Pairing sessions revoked" else "Pairing session revoked"
        val notifyPayload = json.encodeToString(
            WsErrorEvent(
                type = "PAIRING_REVOKED",
                errorCode = "PAIRING_REVOKED",
                error = "电视端已撤销本次受管配对授权",
            ),
        )
        scope.launch {
            for (client in clientsToClose) {
                runCatching { client.session.send(Frame.Text(notifyPayload)) }
                runCatching {
                    client.session.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, reason))
                }
            }
        }
    }

    private fun closeUnauthorizedWsClientsForManagedPairing() {
        val toClose = mutableListOf<WsClientSession>()
        for (client in wsClients) {
            if (!isPairingAuthorized(client.pairingToken)) {
                clearPreviewIfOwnedBy(client)
                toClose += client
            }
        }
        if (toClose.isEmpty()) return
        for (client in toClose) {
            wsClients -= client
        }
        val scope = serverScope ?: return
        val notifyPayload = json.encodeToString(
            WsErrorEvent(
                type = "PAIRING_REQUIRED",
                errorCode = "PAIRING_REQUIRED",
                error = "已开启受管模式，请先在电视本机完成配对授权",
            ),
        )
        scope.launch {
            for (client in toClose) {
                runCatching { client.session.send(Frame.Text(notifyPayload)) }
                runCatching {
                    client.session.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, "Managed pairing required"))
                }
            }
        }
    }

    private suspend fun commitConfigUpdate(
        updated: QuickScreenConfig,
        revokeSessions: Boolean = false,
        enforceManagedPairingOnWs: Boolean = false,
    ) {
        clearActivePreview()
        coordinator.onConfigUpdated(updated)
        if (revokeSessions) {
            revokeAllAuthSessions("Admin credentials updated")
        } else {
            if (enforceManagedPairingOnWs) {
                closeUnauthorizedWsClientsForManagedPairing()
            }
            broadcastSnapshot()
        }
    }

    private suspend fun handleIncomingWsMessage(sender: WsClientSession, rawText: String) {
        val obj = runCatching { json.parseToJsonElement(rawText).jsonObject }.getOrNull() ?: return
        val type = obj["type"]?.jsonPrimitive?.contentOrNull ?: return
        if (type == "AUTH") {
            val passwordRequired = !configRepository.current.security.adminPasswordHash.isNullOrBlank()
            if (passwordRequired) {
                val tok = obj["token"]?.jsonPrimitive?.contentOrNull
                val effectiveTok = tok ?: sender.token
                if (!authService.isValidToken(effectiveTok)) {
                    sender.session.close(CloseReason(CloseReason.Codes.VIOLATED_POLICY, "Unauthorized"))
                    return
                }
            }
            val nextPairingToken = obj["pairing_token"]?.jsonPrimitive?.contentOrNull?.trim()
            if (nextPairingToken != null) {
                val session = pairingRegistry.findSessionByToken(nextPairingToken)
                sender.pairingToken = nextPairingToken.ifBlank { null }
                sender.pairingSessionId = session?.sessionId
                runCatching {
                    sender.session.send(Frame.Text(json.encodeToString(currentStateSnapshot(sender.pairingToken))))
                }
            }
            return
        }
        if (type == "PREVIEW_BRAND_STYLE") {
            if (configRepository.current.security.managedPairingRequired && !isPairingAuthorized(sender.pairingToken)) {
                clearPreviewIfOwnedBy(sender)
                val rejection = json.encodeToString(
                    WsErrorEvent(
                        type = "PREVIEW_REJECTED",
                        errorCode = "PAIRING_REQUIRED",
                        error = "受管模式下需先在电视本机确认配对授权后才能推送实时预览",
                    ),
                )
                runCatching { sender.session.send(Frame.Text(rejection)) }
                return
            }

            val parsed = runCatching {
                json.decodeFromString(BrandStylePreview.serializer(), rawText).clamped()
            }.getOrNull() ?: return

            // Ignore stale previews tagged with an older config_version than committed state
            val previewVer = parsed.configVersion
            if (previewVer != null && previewVer < configRepository.configVersion) {
                return
            }

            synchronized(previewLock) {
                activePreviewOwner = sender
                previewIdleJob?.cancel()
                previewIdleJob = serverScope?.launch {
                    delay(previewIdleTimeoutMs)
                    clearPreviewIfOwnedBy(sender)
                }
            }
            _liveBrandPreview.value = parsed
            broadcastRaw(json.encodeToString(parsed))
        }
    }

    private fun clearPreviewIfOwnedBy(owner: WsClientSession) {
        synchronized(previewLock) {
            if (activePreviewOwner === owner) {
                activePreviewOwner = null
                previewIdleJob?.cancel()
                previewIdleJob = null
                _liveBrandPreview.value = null
            }
        }
    }

    private fun clearActivePreview() {
        synchronized(previewLock) {
            activePreviewOwner = null
            previewIdleJob?.cancel()
            previewIdleJob = null
            _liveBrandPreview.value = null
        }
    }

    private fun extractWsAuthFrame(rawText: String?): WsAuthFrame? {
        if (rawText.isNullOrBlank()) return null
        val obj = runCatching { json.parseToJsonElement(rawText).jsonObject }.getOrNull() ?: return null
        if (obj["type"]?.jsonPrimitive?.contentOrNull != "AUTH") return null
        return WsAuthFrame(
            token = obj["token"]?.jsonPrimitive?.contentOrNull,
            pairingToken = obj["pairing_token"]?.jsonPrimitive?.contentOrNull,
        )
    }

    private suspend fun broadcastSnapshot() {
        for (client in wsClients) {
            val payload = json.encodeToString(currentStateSnapshot(client.pairingToken))
            runCatching { client.session.send(Frame.Text(payload)) }.onFailure {
                wsClients -= client
                clearPreviewIfOwnedBy(client)
            }
        }
    }

    private suspend fun broadcastRaw(payload: String) {
        for (client in wsClients) {
            runCatching { client.session.send(Frame.Text(payload)) }.onFailure {
                wsClients -= client
                clearPreviewIfOwnedBy(client)
            }
        }
    }

    private fun currentStateSnapshot(pairingToken: String? = null): StateSnapshotEvent {
        val snap = coordinator.state.value
        val lanIp = lanIpProvider()
        val activeControlPort = controlPortProvider()
        val managedRequired = configRepository.current.security.managedPairingRequired
        val session = pairingRegistry.findSessionByToken(pairingToken)
        val authorized = !managedRequired ||
            session != null ||
            (pairingApprovedProvider?.invoke() == true)
        return StateSnapshotEvent(
            configVersion = configRepository.configVersion,
            castState = snap.state.name,
            activeCaster = snap.activeCaster,
            activeMode = snap.activeMode,
            lanIp = lanIp,
            quickCode = QuickConnectCode.encodeOrNull(lanIp, activeControlPort),
            managedPairingRequired = managedRequired,
            pairingAuthorized = authorized,
            pairingSession = session?.toDto(),
            hasFirstFrame = snap.hasFirstFrame,
            appInForeground = snap.appInForeground,
            graceRemainingSec = snap.graceRemainingSec,
        )
    }

    private fun currentConfigResponse(): ConfigResponse {
        val cfg = configRepository.current
        val passwordSet = !cfg.security.adminPasswordHash.isNullOrBlank()
        val redactedConfig = cfg.copy(
            security = cfg.security.copy(adminPasswordHash = null),
        )
        return ConfigResponse(
            configVersion = configRepository.configVersion,
            config = redactedConfig,
            broadcastName = cfg.resolvedBroadcastName(),
            adminPasswordSet = passwordSet,
            recoveryWarning = configRepository.recoveryWarning,
            writeProtected = configRepository.isWriteProtected,
        )
    }

    private fun shouldClearCustomBroadcastName(rootObj: JsonObject, patch: ConfigPatchRequest): Boolean {
        if (patch.room?.clearCustomBroadcastName == true) return true
        val roomObj = rootObj["room"] as? JsonObject ?: return false
        if ("custom_broadcast_name" !in roomObj) return false
        val value = roomObj["custom_broadcast_name"]
        return value == null || value is JsonNull || value.jsonPrimitive.contentOrNull.isNullOrBlank()
    }

    private fun applyPatch(
        cfg: QuickScreenConfig,
        patch: ConfigPatchRequest,
        clearCustomBroadcastName: Boolean,
    ): QuickScreenConfig {
        val nextBrand = patch.brand?.let { b ->
            cfg.brand.copy(
                logoVisible = b.logoVisible ?: cfg.brand.logoVisible,
                logoHeightDp = b.logoHeightDp ?: cfg.brand.logoHeightDp,
                companyName = b.companyName ?: cfg.brand.companyName,
                titleFontSizeSp = b.titleFontSizeSp ?: cfg.brand.titleFontSizeSp,
            )
        } ?: cfg.brand

        val nextRoom = patch.room?.let { r ->
            val nextCustom = when {
                clearCustomBroadcastName -> null
                r.customBroadcastName != null -> r.customBroadcastName
                else -> cfg.room.customBroadcastName
            }
            cfg.room.copy(
                roomName = r.roomName ?: cfg.room.roomName,
                roomFontSizeSp = r.roomFontSizeSp ?: cfg.room.roomFontSizeSp,
                customBroadcastName = nextCustom,
            )
        } ?: cfg.room

        val nextDisplay = patch.display?.let { d ->
            cfg.display.copy(
                layout = d.layout ?: cfg.display.layout,
                cardTheme = d.cardTheme ?: cfg.display.cardTheme,
                infoAlign = d.infoAlign ?: cfg.display.infoAlign,
                clock24h = d.clock24h ?: cfg.display.clock24h,
                timeFontSizeSp = d.timeFontSizeSp ?: cfg.display.timeFontSizeSp,
                showDate = d.showDate ?: cfg.display.showDate,
                dateFontSizeSp = d.dateFontSizeSp ?: cfg.display.dateFontSizeSp,
                showWifiHint = d.showWifiHint ?: cfg.display.showWifiHint,
                wifiSsid = d.wifiSsid ?: cfg.display.wifiSsid,
                wifiPassword = d.wifiPassword ?: cfg.display.wifiPassword,
                showQuickCode = d.showQuickCode ?: cfg.display.showQuickCode,
                welcomeNotice = d.welcomeNotice ?: cfg.display.welcomeNotice,
                panelWidthPct = d.panelWidthPct ?: cfg.display.panelWidthPct,
                panelMarginTopDp = d.panelMarginTopDp ?: cfg.display.panelMarginTopDp,
                panelMarginBottomDp = d.panelMarginBottomDp ?: cfg.display.panelMarginBottomDp,
                panelMarginLeftDp = d.panelMarginLeftDp ?: cfg.display.panelMarginLeftDp,
                panelMarginRightDp = d.panelMarginRightDp ?: cfg.display.panelMarginRightDp,
                panelBgOpacityPct = d.panelBgOpacityPct ?: cfg.display.panelBgOpacityPct,
                qrSizeDp = d.qrSizeDp ?: cfg.display.qrSizeDp,
                qrShowText = d.qrShowText ?: cfg.display.qrShowText,
            )
        } ?: cfg.display

        val nextWallpapers = patch.wallpapers?.let { w ->
            cfg.wallpapers.copy(
                fitMode = w.fitMode ?: cfg.wallpapers.fitMode,
                intervalSec = w.intervalSec ?: cfg.wallpapers.intervalSec,
                dynamicMotion = w.dynamicMotion ?: cfg.wallpapers.dynamicMotion,
                hdrEnabled = w.hdrEnabled ?: cfg.wallpapers.hdrEnabled,
                uhdDecode = w.uhdDecode ?: cfg.wallpapers.uhdDecode,
            )
        } ?: cfg.wallpapers

        val nextSecurity = patch.security?.let { s ->
            val nextHash = when {
                s.clearAdminPassword == true -> null
                !s.newAdminPassword.isNullOrBlank() -> authService.hashPassword(s.newAdminPassword)
                else -> cfg.security.adminPasswordHash
            }
            val nextPin = s.castPinStatic?.let { SecurityConfig.requireValidStaticPin(it) }
                ?: cfg.security.castPinStatic
            cfg.security.copy(
                adminPasswordHash = nextHash,
                hideStandbyQr = s.hideStandbyQr ?: cfg.security.hideStandbyQr,
                castPinEnabled = s.castPinEnabled ?: cfg.security.castPinEnabled,
                castPinMode = s.castPinMode ?: cfg.security.castPinMode,
                castPinStatic = nextPin,
                preemptionPolicy = s.preemptionPolicy ?: cfg.security.preemptionPolicy,
                managedPairingRequired = s.managedPairingRequired ?: cfg.security.managedPairingRequired,
                diagnosticsEnabled = s.diagnosticsEnabled ?: cfg.security.diagnosticsEnabled,
            )
        } ?: cfg.security

        val nextSystem = patch.system?.let { sys ->
            cfg.system.copy(
                autoStartOnBoot = sys.autoStartOnBoot ?: cfg.system.autoStartOnBoot,
                keepScreenOn = sys.keepScreenOn ?: cfg.system.keepScreenOn,
                oledPixelShift = sys.oledPixelShift ?: cfg.system.oledPixelShift,
                showDiagnosticsHud = sys.showDiagnosticsHud ?: cfg.system.showDiagnosticsHud,
                webPort = sys.webPort ?: cfg.system.webPort,
                controlPort = sys.controlPort ?: cfg.system.controlPort,
            )
        } ?: cfg.system

        return cfg.copy(
            brand = nextBrand,
            room = nextRoom,
            display = nextDisplay,
            wallpapers = nextWallpapers,
            security = nextSecurity,
            system = nextSystem,
        )
    }

    private fun isAllowedOrigin(originHeader: String, hostHeader: String?): Boolean {
        val uri = runCatching { URI.create(originHeader.trim()) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme != "http" && scheme != "https") return false
        val originHost = uri.host?.lowercase() ?: return false
        val originPort = if (uri.port > 0) uri.port else if (scheme == "https") 443 else 80

        if (!hostHeader.isNullOrBlank()) {
            val parsedHost = runCatching { URI.create("http://${hostHeader.trim()}") }.getOrNull()
            if (parsedHost != null) {
                val reqHost = parsedHost.host?.lowercase()
                val reqPort = if (parsedHost.port > 0) parsedHost.port else actualPort
                if (originHost == reqHost && originPort == reqPort) {
                    return true
                }
            }
        }

        val allowedLanHosts = setOf("127.0.0.1", "localhost", lanIpProvider().lowercase()).filter { it.isNotBlank() }
        return originHost in allowedLanHosts && originPort == actualPort
    }

    private suspend fun streamPartToBoundedTempFile(
        part: PartData.FileItem,
        maxBytes: Long,
        tempDir: Path,
        prefix: String,
        limitErrorMessage: String,
    ): Path {
        val tempFile = Files.createTempFile(tempDir, prefix, ".upload")
        val channel = part.provider()
        val buf = ByteArray(8192)
        var total = 0L
        try {
            Files.newOutputStream(tempFile).use { out ->
                while (true) {
                    val n = channel.readAvailable(buf, 0, buf.size)
                    if (n <= 0) break
                    total += n
                    if (total > maxBytes) {
                        throw MediaStorageException(limitErrorMessage)
                    }
                    out.write(buf, 0, n)
                }
            }
            return tempFile
        } catch (e: Exception) {
            Files.deleteIfExists(tempFile)
            throw e
        }
    }

    private fun deleteRecursively(dir: Path) {
        runCatching {
            if (Files.exists(dir)) {
                Files.walk(dir).use { stream ->
                    stream.sorted(Comparator.reverseOrder()).forEach { Files.deleteIfExists(it) }
                }
            }
        }
    }

    private fun isPairingAuthorized(pairingToken: String?): Boolean {
        if (pairingRegistry.isValidPairingToken(pairingToken)) return true
        val legacy = pairingApprovedProvider
        if (legacy != null && legacy()) return true
        return false
    }

    private suspend fun ApplicationCall.requireAuthorized(requirePairing: Boolean = true): Boolean {
        val cfg = configRepository.current
        val hash = cfg.security.adminPasswordHash
        if (!hash.isNullOrBlank()) {
            val authHeader = request.headers[HttpHeaders.Authorization]
            val token = authHeader?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }?.substring(7)?.trim()
            if (!authService.isValidToken(token)) {
                respond(HttpStatusCode.Unauthorized, ErrorResponse("Admin authentication required"))
                return false
            }
        }
        if (requirePairing && cfg.security.managedPairingRequired) {
            val pairingToken = request.headers[HEADER_PAIRING_TOKEN]?.trim()
            if (!isPairingAuthorized(pairingToken)) {
                respond(
                    HttpStatusCode.Forbidden,
                    ErrorResponse(
                        error = "请在电视本机确认管理员配对授权后再进行管理",
                        errorCode = "PAIRING_REQUIRED",
                    ),
                )
                return false
            }
        }
        return true
    }

    private suspend fun ApplicationCall.respondStaticAsset(name: String, contentType: ContentType) {
        val bytes = staticAssetsProvider(name) ?: loadClasspathWebAsset(name)
        if (bytes == null) {
            respondText("Asset not found: $name", status = HttpStatusCode.NotFound)
        } else {
            respondBytes(bytes, contentType)
        }
    }

    companion object {
        const val HEADER_PAIRING_TOKEN = "X-QuickScreen-Pairing-Token"
        const val HEADER_PAIRING_SECRET = "X-QuickScreen-Pairing-Secret"

        private const val WS_AUTH_TIMEOUT_MS = 5_000L
        private const val MAX_BACKUP_UPLOAD_BYTES = 128L * 1024L * 1024L
        private const val MAX_APK_UPLOAD_BYTES = 150L * 1024L * 1024L

        fun loadClasspathWebAsset(name: String): ByteArray? =
            WebAdminServer::class.java.classLoader
                ?.getResourceAsStream("web-admin/$name")
                ?.use { it.readBytes() }
    }
}

class GitHubReleaseUpdateChecker(
    private val currentVersion: String,
    private val apiUrl: String = "https://api.github.com/repos/quickscreen/quickscreen/releases/latest",
) : UpdateChecker {
    private val json = Json { ignoreUnknownKeys = true }

    override suspend fun check(): UpdateCheckResponse {
        return try {
            val conn = URI.create(apiUrl).toURL().openConnection() as HttpURLConnection
            conn.requestMethod = "GET"
            conn.connectTimeout = 3_000
            conn.readTimeout = 3_000
            conn.setRequestProperty("Accept", "application/vnd.github+json")
            conn.setRequestProperty("User-Agent", "QuickScreen-TV/$currentVersion")
            if (conn.responseCode !in 200..299) {
                return UpdateCheckResponse(currentVersion = currentVersion, offline = true)
            }
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            val root = json.parseToJsonElement(body).jsonObject
            val tag = root["tag_name"]?.jsonPrimitive?.content?.removePrefix("v")
            val url = root["html_url"]?.jsonPrimitive?.content
            UpdateCheckResponse(
                currentVersion = currentVersion,
                latestVersion = tag,
                updateAvailable = !tag.isNullOrBlank() && tag != currentVersion,
                offline = false,
                releaseUrl = url,
            )
        } catch (_: Exception) {
            UpdateCheckResponse(currentVersion = currentVersion, offline = true)
        }
    }
}

// Called only after requireAuthorized has checked the current password and pairing policy.
// Anonymous first-time setup over the LAN must not opt the TV into receiving test traffic.
internal fun mayEnableDiagnostics(security: SecurityConfig, remoteAddress: String): Boolean =
    !security.adminPasswordHash.isNullOrBlank() || security.managedPairingRequired ||
        remoteAddress in setOf("127.0.0.1", "::1", "0:0:0:0:0:0:0:1")
