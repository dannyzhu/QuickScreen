package com.quickscreen.tv.backup

import com.quickscreen.tv.config.QuickScreenConfig
import com.quickscreen.tv.config.wallpaperCompanions
import com.quickscreen.tv.config.QuickScreenConfigRepository
import kotlinx.serialization.encodeToString
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

class BackupArchiveException(message: String, cause: Throwable? = null) : RuntimeException(message, cause)

class BackupArchiveService(
    private val maxUncompressedBytes: Long = 128L * 1024L * 1024L,
    private val maxEntries: Int = 128,
) {
    fun exportBackup(
        config: QuickScreenConfig,
        mediaDir: Path,
        outputZip: Path,
    ) {
        outputZip.parent?.let { Files.createDirectories(it) }
        val tmp = outputZip.resolveSibling("${outputZip.fileName}.tmp")
        try {
            Files.newOutputStream(tmp).use { out ->
                exportBackupToStream(config, mediaDir, out)
            }
            Files.move(tmp, outputZip, StandardCopyOption.REPLACE_EXISTING)
        } catch (e: Exception) {
            Files.deleteIfExists(tmp)
            throw e
        }
    }

    fun exportBackupToBytes(
        config: QuickScreenConfig,
        mediaDir: Path,
    ): ByteArray {
        val out = ByteArrayOutputStream()
        exportBackupToStream(config, mediaDir, out)
        return out.toByteArray()
    }

    fun exportBackupToStream(
        config: QuickScreenConfig,
        mediaDir: Path,
        outputStream: OutputStream,
    ) {
        val clamped = config.clamped()
        val configBytes = QuickScreenConfigRepository.json
            .encodeToString(clamped)
            .toByteArray(StandardCharsets.UTF_8)

        var totalBytes = configBytes.size.toLong()
        var entryCount = 1
        if (totalBytes > maxUncompressedBytes) {
            throw BackupArchiveException("Backup config exceeds maximum uncompressed budget ($maxUncompressedBytes bytes)")
        }

        val referencedNames = referencedMediaFileNames(clamped)
        val filesToExport = mutableListOf<Pair<String, Path>>()
        if (Files.isDirectory(mediaDir)) {
            val normalizedRoot = mediaDir.toAbsolutePath().normalize()
            for (fileName in referencedNames.sorted()) {
                val file = normalizedRoot.resolve(fileName).normalize()
                if (file.parent != normalizedRoot || !Files.isRegularFile(file)) {
                    throw BackupArchiveException("Referenced media file missing during export: media/$fileName")
                }
                entryCount += 1
                if (entryCount > maxEntries) {
                    throw BackupArchiveException("Backup archive exceeds maximum entry count ($maxEntries)")
                }
                val fileSize = Files.size(file)
                totalBytes += fileSize
                if (totalBytes > maxUncompressedBytes) {
                    throw BackupArchiveException(
                        "Backup export exceeds maximum uncompressed size limit ($maxUncompressedBytes bytes)",
                    )
                }
                filesToExport += fileName to file
            }
        } else if (referencedNames.isNotEmpty()) {
            throw BackupArchiveException("Referenced media directory missing during export: $mediaDir")
        }

        ZipOutputStream(outputStream).use { zos ->
            zos.putNextEntry(ZipEntry("config.json"))
            zos.write(configBytes)
            zos.closeEntry()

            for ((fileName, file) in filesToExport) {
                zos.putNextEntry(ZipEntry("media/$fileName"))
                Files.copy(file, zos)
                zos.closeEntry()
            }
        }
    }

    fun importBackup(
        inputZip: Path,
        targetMediaDir: Path,
        currentConfig: QuickScreenConfig,
        keepRoomName: Boolean = true,
        fullRestore: Boolean = false,
    ): QuickScreenConfig {
        if (!Files.isRegularFile(inputZip)) {
            throw BackupArchiveException("Backup archive does not exist: $inputZip")
        }
        return Files.newInputStream(inputZip).use { stream ->
            importBackupStream(stream, targetMediaDir, currentConfig, keepRoomName, fullRestore)
        }
    }

    fun importBackupBytes(
        zipBytes: ByteArray,
        targetMediaDir: Path,
        currentConfig: QuickScreenConfig,
        keepRoomName: Boolean = true,
        fullRestore: Boolean = false,
    ): QuickScreenConfig =
        importBackupStream(
            ByteArrayInputStream(zipBytes),
            targetMediaDir,
            currentConfig,
            keepRoomName,
            fullRestore,
        )

    fun importBackupStream(
        inputStream: InputStream,
        targetMediaDir: Path,
        currentConfig: QuickScreenConfig,
        keepRoomName: Boolean = true,
        fullRestore: Boolean = false,
    ): QuickScreenConfig {
        val stagingDir = Files.createTempDirectory("qsbackup-stage-")
        val stagedMediaDir = stagingDir.resolve("media").also { Files.createDirectories(it) }
        val stagedMediaNames = linkedSetOf<String>()
        var configJsonRaw: String? = null
        var totalBytes = 0L
        var entryCount = 0

        try {
            try {
                ZipInputStream(inputStream).use { zis ->
                    while (true) {
                        val entry = zis.nextEntry ?: break
                        entryCount += 1
                        if (entryCount > maxEntries) {
                            throw BackupArchiveException("Backup archive exceeds maximum entry count ($maxEntries)")
                        }
                        val entryName = entry.name
                        validateEntryPath(entryName)

                        if (entry.isDirectory) {
                            zis.closeEntry()
                            continue
                        }

                        when {
                            entryName == "config.json" -> {
                                val remaining = maxUncompressedBytes - totalBytes
                                val content = readBoundedBytes(zis, minOf(remaining, 2L * 1024L * 1024L))
                                totalBytes += content.size
                                configJsonRaw = String(content, StandardCharsets.UTF_8)
                            }

                            entryName.startsWith("media/") -> {
                                val fileName = entryName.removePrefix("media/")
                                if (!isSafeMediaFileName(fileName)) {
                                    throw BackupArchiveException("Unsafe media file name in archive: $entryName")
                                }
                                val stagedFile = stagedMediaDir.resolve(fileName).normalize()
                                if (stagedFile.parent != stagedMediaDir) {
                                    throw BackupArchiveException("Path traversal detected for media entry: $fileName")
                                }
                                val written = copyBoundedToFile(zis, stagedFile, maxUncompressedBytes - totalBytes)
                                totalBytes += written
                                stagedMediaNames += fileName
                            }

                            else -> {
                                throw BackupArchiveException("Unexpected archive entry outside config.json/media/: $entryName")
                            }
                        }
                        zis.closeEntry()
                    }
                }
            } catch (e: BackupArchiveException) {
                throw e
            } catch (e: Exception) {
                throw BackupArchiveException("Failed to read backup archive: ${e.message}", e)
            }

            val rawJson = configJsonRaw
                ?: throw BackupArchiveException("Backup archive is missing config.json")

            val parsed = try {
                QuickScreenConfigRepository.json
                    .decodeFromString(QuickScreenConfig.serializer(), rawJson)
                    .clamped()
            } catch (e: Exception) {
                throw BackupArchiveException("Invalid config.json in backup archive: ${e.message}", e)
            }

            // Verify every media file referenced by the imported config is present in the archive
            val requiredMedia = referencedMediaFileNames(parsed)
            for (required in requiredMedia) {
                if (required !in stagedMediaNames) {
                    throw BackupArchiveException("Backup archive is missing referenced media file: media/$required")
                }
            }

            val mediaToCommit = if (fullRestore) stagedMediaNames else requiredMedia
            commitStagedMediaAtomically(stagedMediaDir, mediaToCommit, targetMediaDir)

            return if (fullRestore) {
                val mergedRoom = if (keepRoomName) {
                    parsed.room.copy(
                        roomName = currentConfig.room.roomName,
                        customBroadcastName = currentConfig.room.customBroadcastName,
                    )
                } else {
                    parsed.room
                }
                parsed.copy(
                    // Permission to accept diagnostic traffic belongs to this device.
                    security = parsed.security.copy(diagnosticsEnabled = false),
                    deviceId = currentConfig.deviceId,
                    room = mergedRoom,
                ).clamped()
            } else {
                // Default safe clone: clone ONLY brand, display layout/typography, wallpapers & referenced media.
                // Preserve target deviceId, roomName/customBroadcastName (when keepRoomName=true), security & system!
                val mergedRoom = if (keepRoomName) {
                    currentConfig.room.copy(roomFontSizeSp = parsed.room.roomFontSizeSp)
                } else {
                    parsed.room
                }
                currentConfig.copy(
                    brand = parsed.brand,
                    room = mergedRoom,
                    display = parsed.display,
                    wallpapers = parsed.wallpapers,
                ).clamped()
            }
        } finally {
            deleteRecursively(stagingDir)
        }
    }

    private fun commitStagedMediaAtomically(
        stagedMediaDir: Path,
        fileNames: Set<String>,
        targetMediaDir: Path,
    ) {
        if (fileNames.isEmpty()) return
        Files.createDirectories(targetMediaDir)
        val normalizedTarget = targetMediaDir.toAbsolutePath().normalize()
        val rollbackDir = Files.createTempDirectory("qsbackup-rollback-")
        val backedUp = mutableListOf<Pair<Path, Path>>()
        val newlyCreated = mutableListOf<Path>()

        try {
            for (fileName in fileNames) {
                val src = stagedMediaDir.resolve(fileName).normalize()
                val dest = normalizedTarget.resolve(fileName).normalize()
                if (dest.parent != normalizedTarget) {
                    throw BackupArchiveException("Path traversal detected for media entry: $fileName")
                }
                if (Files.exists(dest)) {
                    val backupCopy = rollbackDir.resolve(fileName)
                    Files.copy(dest, backupCopy, StandardCopyOption.REPLACE_EXISTING)
                    backedUp += dest to backupCopy
                } else {
                    newlyCreated.add(dest)
                }
                val tmp = normalizedTarget.resolve("$fileName.qsimport.tmp")
                try {
                    Files.copy(src, tmp, StandardCopyOption.REPLACE_EXISTING)
                    Files.move(tmp, dest, StandardCopyOption.REPLACE_EXISTING)
                } finally {
                    Files.deleteIfExists(tmp)
                }
            }
        } catch (e: Exception) {
            // Roll back all committed files on failure
            for (created in newlyCreated) {
                runCatching { Files.deleteIfExists(created) }
            }
            for ((original, backupCopy) in backedUp) {
                runCatching { Files.copy(backupCopy, original, StandardCopyOption.REPLACE_EXISTING) }
            }
            if (e is BackupArchiveException) throw e
            throw BackupArchiveException("Failed to commit staged media files: ${e.message}", e)
        } finally {
            deleteRecursively(rollbackDir)
        }
    }

    private fun referencedMediaFileNames(config: QuickScreenConfig): Set<String> {
        val names = linkedSetOf<String>()
        config.brand.logoFile?.let { extractReferencedFileName(it)?.let(names::add) }
        for (item in config.wallpapers.items) {
            extractReferencedFileName(item.file)?.let {
                names.add(it)
                // A backup may be exported without a password. Transfer just the
                // display layers. HEIC originals may carry GPS and stay on this TV.
                names.addAll(wallpaperCompanions(it).filter { path -> path.endsWith(".gain") })
            }
        }
        return names
    }

    private fun extractReferencedFileName(rawPath: String): String? {
        val trimmed = rawPath.trim()
        if (trimmed.isEmpty() || trimmed.startsWith("builtin://")) return null
        val fileName = trimmed.removePrefix("media/")
        if (!isSafeMediaFileName(fileName) || fileName.endsWith(".heic", ignoreCase = true)) {
            throw BackupArchiveException("Unsafe media file reference in config: $rawPath")
        }
        return fileName
    }

    private fun validateEntryPath(rawName: String) {
        if (rawName.isBlank()) {
            throw BackupArchiveException("Empty zip entry path")
        }
        if (rawName.startsWith("/") || rawName.startsWith("\\") || rawName.contains('\\') || rawName.contains(':')) {
            throw BackupArchiveException("Zip-slip blocked: absolute or invalid path '$rawName'")
        }
        val segments = rawName.split('/')
        if (segments.any { it == ".." || it == "." }) {
            throw BackupArchiveException("Zip-slip blocked: traversal segment in '$rawName'")
        }
    }

    private fun isSafeMediaFileName(name: String): Boolean {
        if (name.isBlank() || name.contains('/') || name.contains('\\') || name == "." || name == "..") {
            return false
        }
        return name.all { it.isLetterOrDigit() || it == '.' || it == '-' || it == '_' }
    }

    private fun readBoundedBytes(zis: ZipInputStream, remainingLimit: Long): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var readTotal = 0L
        while (true) {
            val n = zis.read(buf)
            if (n < 0) break
            readTotal += n
            if (readTotal > remainingLimit) {
                throw BackupArchiveException("Backup archive exceeds maximum uncompressed size limit")
            }
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    private fun copyBoundedToFile(zis: ZipInputStream, dest: Path, remainingLimit: Long): Long {
        val buf = ByteArray(8192)
        var readTotal = 0L
        Files.newOutputStream(dest).use { out ->
            while (true) {
                val n = zis.read(buf)
                if (n < 0) break
                readTotal += n
                if (readTotal > remainingLimit) {
                    throw BackupArchiveException("Backup archive exceeds maximum uncompressed size limit")
                }
                out.write(buf, 0, n)
            }
        }
        return readTotal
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
}
