package com.quickscreen.tv.config

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.nio.charset.StandardCharsets
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.concurrent.atomic.AtomicLong

class ConfigWriteProtectedException(message: String) : IllegalStateException(message)

class QuickScreenConfigRepository(
    private val configPath: Path,
) {
    private val backupPath: Path = configPath.resolveSibling("${configPath.fileName}.bak")
    private val lock = Any()
    private val versionCounter = AtomicLong(1L)
    private val _configFlow = MutableStateFlow(QuickScreenConfig().clamped())
    val configFlow: StateFlow<QuickScreenConfig> = _configFlow.asStateFlow()

    @Volatile
    var recoveredFromCorruption: Boolean = false
        private set

    @Volatile
    var recoveryWarning: String? = null
        private set

    @Volatile
    var isWriteProtected: Boolean = false
        private set

    val configVersion: Long
        get() = versionCounter.get()

    val current: QuickScreenConfig
        get() = _configFlow.value

    fun loadOrCreate(): QuickScreenConfig = synchronized(lock) {
        recoveredFromCorruption = false
        recoveryWarning = null
        isWriteProtected = false

        val primaryExists = Files.exists(configPath)
        if (primaryExists) {
            val parsedPrimary = tryParseConfig(configPath)
            if (parsedPrimary != null) {
                if (!Files.isRegularFile(backupPath)) {
                    runCatching { writeAtomicTo(backupPath, parsedPrimary) }
                }
                _configFlow.value = parsedPrimary
                return parsedPrimary
            }

            // Primary file exists on disk but is corrupt/unreadable -> attempt backup recovery
            val parsedBackup = tryParseConfig(backupPath)
            if (parsedBackup != null) {
                writeAtomicTo(configPath, parsedBackup)
                recoveredFromCorruption = true
                isWriteProtected = false
                recoveryWarning = "主配置文件已损坏，已从最近有效备份自动恢复（设备 ID 与安全设置已保留）"
                _configFlow.value = parsedBackup
                return parsedBackup
            }

            // Both primary and backup are unusable -> enter write-protected safe mode without wiping disk
            recoveredFromCorruption = false
            isWriteProtected = true
            recoveryWarning = "配置文件已损坏且无可用备份，已暂停远程写入以保护设备凭据，请在电视本机确认恢复"
            val fallback = QuickScreenConfig().clamped()
            _configFlow.value = fallback
            return fallback
        }

        // Primary does not exist: check if a valid backup survived an interrupted move
        val parsedBackup = tryParseConfig(backupPath)
        if (parsedBackup != null) {
            writeAtomicTo(configPath, parsedBackup)
            recoveredFromCorruption = true
            isWriteProtected = false
            recoveryWarning = "主配置文件缺失，已从最近有效备份自动恢复"
            _configFlow.value = parsedBackup
            return parsedBackup
        }

        // True first boot
        val fresh = QuickScreenConfig().clamped()
        writePrimaryAndBackup(fresh)
        _configFlow.value = fresh
        return fresh
    }

    fun save(config: QuickScreenConfig): QuickScreenConfig = synchronized(lock) {
        ensureWritableLocked()
        val clamped = config.clamped()
        writePrimaryAndBackup(clamped)
        _configFlow.value = clamped
        versionCounter.incrementAndGet()
        clamped
    }

    fun update(transform: (QuickScreenConfig) -> QuickScreenConfig): QuickScreenConfig = synchronized(lock) {
        ensureWritableLocked()
        val next = transform(_configFlow.value).clamped()
        writePrimaryAndBackup(next)
        _configFlow.value = next
        versionCounter.incrementAndGet()
        next
    }

    fun resetFromLocalDevice(): QuickScreenConfig = synchronized(lock) {
        isWriteProtected = false
        recoveredFromCorruption = false
        recoveryWarning = null
        val fresh = QuickScreenConfig().clamped()
        writePrimaryAndBackup(fresh)
        _configFlow.value = fresh
        versionCounter.incrementAndGet()
        fresh
    }

    private fun ensureWritableLocked() {
        if (isWriteProtected) {
            throw ConfigWriteProtectedException(
                recoveryWarning ?: "Configuration repository is write-protected after corruption",
            )
        }
    }

    private fun tryParseConfig(path: Path): QuickScreenConfig? {
        if (!Files.isRegularFile(path)) return null
        return runCatching {
            val raw = String(Files.readAllBytes(path), StandardCharsets.UTF_8)
            json.decodeFromString(QuickScreenConfig.serializer(), raw).clamped()
        }.getOrNull()
    }

    private fun writePrimaryAndBackup(config: QuickScreenConfig) {
        writeAtomicTo(configPath, config)
        writeAtomicTo(backupPath, config)
    }

    private fun writeAtomicTo(targetPath: Path, config: QuickScreenConfig) {
        val parent = targetPath.parent
        if (parent != null) {
            Files.createDirectories(parent)
        }
        val tmpPath = targetPath.resolveSibling("${targetPath.fileName}.tmp")
        val payload = json.encodeToString(config)
        Files.write(tmpPath, payload.toByteArray(StandardCharsets.UTF_8))
        try {
            Files.move(
                tmpPath,
                targetPath,
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(tmpPath, targetPath, StandardCopyOption.REPLACE_EXISTING)
        }
    }

    companion object {
        val json: Json = Json {
            prettyPrint = true
            encodeDefaults = true
            ignoreUnknownKeys = true
            explicitNulls = true
        }
    }
}
